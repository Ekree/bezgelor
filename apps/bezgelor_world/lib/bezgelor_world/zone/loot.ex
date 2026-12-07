defmodule BezgelorWorld.Zone.Loot do
  @moduledoc """
  Loot inside a zone instance: corpse tags, loot pinatas, pickup, vacuum,
  group loot rules (need/greed rolls, round robin, master loot), bag-full
  overflow to mail, and the progression feed. Replaces the old
  "credits and junk straight into the bag" `KillLoot`.

  The zone calls one function per event: `damaged/3` (a player hit a
  creature: tagging), `killed/4` (a creature died), `request/3` (the loot
  messages from `BezgelorWorld.Handler.LootHandler`), `tick/2` (each second:
  roll and free-for-all timers, pinata expiry, stale tags), `left/2` (logout,
  teleport) and `introduce/3` (a player entering sees its party's pinatas).
  Its state lives in `state.loot`. Pure decisions are in
  `BezgelorWorld.Loot.{Profile, Roller, Rules}`.

  ## What the client expects (decompiled handlers)

    * A drop is a **PinataLoot unit** (EntityType 18; model CreatureId = the
      LootPinataInfo creature, ItemId, ItemCount, LootType) whose unit id is
      the drop's LootUnitId. ServerLootNotify (OwnerUnitId = the corpse)
      registers the drops in the client's loot manager and queues them on the
      corpse, which "explodes" them when its death animation reaches its loot
      event (or at once when no such event): the pinata bits fly out.
    * The client picks up **cash** by itself when the player walks within
      2 x radius of it (GameFormula 428), and **items** when the player clicks
      a pinata or presses the Vacuum key (ClientLootVacuum, enabled while a
      lootable item pinata is within 30 units, GameFormula 326, or a lootable
      cash pinata is anywhere, so the vacuum takes cash at any distance). Both send
      ClientLootItem (or ClientLootVacuum); the server decides.
    * The key is offered for the pinata **units the client has**, so a pinata is
      in view like any unit: destroyed for a member beyond 220 units, sent
      again within 200 (`tick/2`, `BezgelorProtocol.CreatureView`'s ranges).
    * ServerLootGrant removes the pinata (the client destroys the unit and
      fires LootTakenBy); the item itself arrives as ServerItemAdd, credits as
      ServerChannelUpdateLoot + ServerCombatReward.
    * Rolls: a drop with RequiresRoll is in GameLib.GetLootRolls (the
      NeedVsGreed popup); ClientLootRollAction answers; ServerLootRoll tells
      the party each choice; ServerLootWinner ends it, listing every Need and
      Greed roll, the winner's included (need rolls are sent as value + 100).
    * Master loot: a drop with a master list is in GameLib.GetMasterLoot;
      the master's ClientLootAssignMaster picks the member.

  ## Who loots (tagging)

  Solo-rank creatures are "soft kill" (the client's IsSoftKill): every player
  who fought it (its threat list) gets loot, one roll of the table per party
  (a player alone, or a group with its members near the corpse). Group and
  raid creatures are tagged by the first player to hit them
  (ServerUnitTagOwner 0x093E, which greys the nameplate for everyone else):
  only that player's party loots. A tag lapses when the creature leaves
  combat. See `BezgelorWorld.Loot.Profile` and `BezgelorWorld.Loot.Rules`.
  """

  alias BezgelorCore.{AI, Entity, EntityId}
  alias BezgelorProtocol.{Connection, CreatureView, PacketWriter}

  alias BezgelorProtocol.Packets.World.{
    LootItem,
    ServerChannelUpdateLoot,
    ServerCombatReward,
    ServerEntityCreate,
    ServerEntityDestroy,
    ServerLootCanLoot,
    ServerLootGrant,
    ServerLootNotification,
    ServerLootNotify,
    ServerLootRemove,
    ServerLootRoll,
    ServerLootWinner,
    ServerUnitTagOwner
  }

  alias BezgelorWorld.Group.Manager, as: Groups
  alias BezgelorWorld.Loot.{Config, DropLog, Profile, Roller, Rules, Seed}
  alias BezgelorWorld.Zone.Creatures

  require Logger

  @currency_credits 1

  defstruct drops: %{}, tags: %{}, round_robin: %{}

  @type t :: %__MODULE__{}

  @doc "A fresh loot state."
  def new, do: %__MODULE__{}

  defp loot(state), do: Map.get(state, :loot) || %__MODULE__{}
  defp put_loot(state, loot), do: Map.put(state, :loot, loot)

  # ---------------------------------------------------------------------------
  # Tagging
  # ---------------------------------------------------------------------------

  @doc "A player hit a creature: the first player hit tags it (`{player_guid, group_id}`)."
  @spec damaged(map(), non_neg_integer(), non_neg_integer()) :: map()
  def damaged(state, creature_guid, attacker_guid) do
    l = loot(state)

    with false <- Map.has_key?(l.tags, creature_guid),
         true <- EntityId.player?(attacker_guid),
         %{character: %{id: cid}} <- state.player_info[attacker_guid] do
      group_id = Groups.group_id(cid) || 0
      tag = {attacker_guid, group_id}
      state = set_creature_tag(state, creature_guid, tag)
      :telemetry.execute([:bezgelor, :loot, :tag], %{count: 1}, %{zone_id: state.zone_id})
      Logger.debug("[Loot] #{creature_guid} tagged by #{attacker_guid} (group #{group_id})")
      put_loot(state, %{loot(state) | tags: Map.put(l.tags, creature_guid, tag)})
    else
      _ -> state
    end
  end

  defp set_creature_tag(state, creature_guid, {unit, group}) do
    packet = %ServerUnitTagOwner{unit_id: creature_guid, tag_owner_unit_id: unit, group_tag_owner: group}
    data = encode(packet)

    for pid <- BezgelorWorld.CreatureViewers.viewers(creature_guid),
        do: Connection.send_packet(pid, :server_unit_tag_owner, data)

    tag = if unit == 0 and group == 0, do: nil, else: {unit, group}

    %{
      state
      | zone_creatures:
          Creatures.update(state.zone_creatures, creature_guid, &Map.put(&1, :tag, tag))
    }
  end

  defp clear_tag(state, creature_guid) do
    l = loot(state)

    if Map.has_key?(l.tags, creature_guid) do
      state
      |> set_creature_tag(creature_guid, {0, 0})
      |> put_loot(%{l | tags: Map.delete(l.tags, creature_guid)})
    else
      state
    end
  end

  # ---------------------------------------------------------------------------
  # Kills
  # ---------------------------------------------------------------------------

  @doc """
  A creature died: roll its loot for each looting party and drop the pinatas.
  `killer` and `guids` are the killer and the creature's threat list.
  """
  @spec killed(map(), non_neg_integer(), [non_neg_integer()], Entity.t()) :: map()
  def killed(state, killer, guids, %Entity{creature_id: creature_id} = creature) when is_integer(creature_id) do
    l = loot(state)
    tag = Map.get(l.tags, creature.guid)
    state = put_loot(state, %{l | tags: Map.delete(l.tags, creature.guid)})
    state = %{state | zone_creatures: Creatures.update(state.zone_creatures, creature.guid, &Map.delete(&1, :tag))}
    config = Config.get()
    profile = Profile.for_creature(creature_id, creature.level || 1, config)

    if Profile.lootable?(profile) do
      parties = parties(state, profile, tag, Enum.uniq([killer | guids]), creature.position, config)
      Enum.reduce(parties, state, &drop_for_party(&2, &1, profile, creature, config))
    else
      state
    end
  rescue
    error ->
      Logger.warning("[Loot] Loot for #{creature.guid} failed: #{Exception.format(:error, error, __STACKTRACE__)}")
      state
  end

  def killed(state, _killer, _guids, _creature), do: state

  # The looting parties: `%{members: [guid], group_id, settings}`.
  defp parties(state, profile, tag, contributors, position, config) do
    players = Enum.filter(contributors, &Map.has_key?(state.player_info, &1))

    tagged =
      case {profile.hard_tag, tag} do
        {true, {tagger, group_id}} -> party_of(state, tagger, group_id, position, config)
        _ -> nil
      end

    if tagged do
      [tagged]
    else
      players
      |> Enum.map(&party_of(state, &1, current_group(state, &1), position, config))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.key)
    end
  end

  defp current_group(state, guid) do
    case state.player_info[guid] do
      %{character: %{id: cid}} -> Groups.group_id(cid) || 0
      _ -> 0
    end
  end

  # A player's party: alone, or its group's members in this instance near the corpse.
  defp party_of(state, guid, group_id, position, config) do
    settings = if group_id not in [0, nil], do: Groups.loot_settings(group_id)

    cond do
      settings != nil ->
        cid = char_field(state, guid, :id)
        member_cids = if cid, do: Groups.members(cid), else: []

        members =
          for mcid <- member_cids,
              mguid = EntityId.player(mcid),
              eligible?(state, mguid, position, config.group_range),
              do: mguid

        members = if members == [] and Map.has_key?(state.player_info, guid), do: [guid], else: members

        if members == [],
          do: nil,
          else: %{
            key: {:group, group_id},
            group_id: group_id,
            members: Enum.sort(members),
            settings: settings
          }

      Map.has_key?(state.player_info, guid) ->
        %{key: {:solo, guid}, group_id: nil, members: [guid], settings: nil}

      true ->
        nil
    end
  end

  defp eligible?(state, guid, position, range) do
    with %{ghost: nil} <- state.player_info[guid],
         %Entity{position: p, health: h} when is_integer(h) and h > 0 <- state.entities[guid] do
      distance(p, position) <= range
    else
      _ -> false
    end
  end

  @doc """
  A harvest node was gathered (`BezgelorWorld.Zone.Harvest`): its `drops`
  (`%{kind: :item, item_id, count, quality, source: :harvest}`) appear as
  pinatas around the node. Who may take them follows the harvester's group
  **harvest rule** (GroupLib.HarvestLootRule, set in the group window):

    * **FirstTagger** (1, the default, shown as "Free for All"), or no group:
      the harvester alone;
    * **RoundRobin** (0): the group members near the node take the drops in
      turn, one drop each as the counter runs (a drop belongs to its turn's
      member for `round_robin_ffa_after_ms`, then anyone in the party).

  Picking one up puts a supply satchel material in the satchel when it has room.
  """
  @spec harvested(map(), non_neg_integer(), Entity.t(), [map()]) :: map()
  def harvested(state, _guid, _node, []), do: state

  def harvested(state, guid, %Entity{} = node, drops) do
    config = Config.get()
    {party, rule} = harvest_party(state, guid, node.position, config)

    # The node is destroyed before this function runs. Attach the loot
    # notification to the living harvester, not the destroyed node.
    loot_owner = %{node | guid: guid}

    place_drops(
      state,
      party,
      drops,
      loot_owner,
      config,
      %{tier: :harvest, creature_id: node.creature_id, name: node.name, level: node.level},
      rule
    )
  end

  @doc """
  The party that shares a harvest at `position` and the rule it uses (nil: by
  the item's quality, for a solo harvester). Pure given the zone state.
  """
  def harvest_party(state, guid, position, config) do
    solo = %{key: {:solo, guid}, group_id: nil, members: [guid], settings: nil}
    group_id = current_group(state, guid)

    with true <- group_id not in [0, nil],
         %{settings: %{harvest_rule: 0}} = party <- party_of(state, guid, group_id, position, config) do
      {party, :round_robin}
    else
      _ -> {solo, nil}
    end
  end

  defp drop_for_party(state, party, profile, creature, config) do
    classes = for g <- party.members, c = char_field(state, g, :class), do: c
    # (the process's own generator, unless a test build has fixed the loot seed: BezgelorWorld.Loot.Seed)
    drops = Roller.roll(profile, config: config, classes: classes, rand: Seed.rand({:kill, creature.creature_id}))
    place_drops(state, party, drops, creature, config, profile)
  end

  defp place_drops(state, party, drops, creature, config, profile, rule_override \\ nil) do
    now = now()

    {entries, rr} =
      Enum.map_reduce(drops, Map.get(loot(state).round_robin, party.group_id, 0), fn drop, rr ->
        rule = rule_override || Rules.rule_for(if(drop.kind == :cash, do: :cash, else: drop.quality), party.settings)
        master = leader_guid(party)

        {rule_state, rr} =
          Rules.open(rule, party.members, %{
            now: now,
            round_robin: rr,
            round_robin_ffa_after_ms: config.round_robin_ffa_after_ms,
            roll_time_ms: config.roll_time_ms,
            master_ffa_after_ms: config.master_ffa_after_ms,
            master: master
          })

        guid = BezgelorWorld.WorldManager.generate_guid(:object)

        entry =
          Map.merge(rule_state, %{
            id: guid,
            owner: creature.guid,
            creature_id: creature.creature_id,
            position: scatter(creature.position, config.pinata_scatter),
            drop: drop,
            members: party.members,
            group_id: party.group_id,
            pinata_creature: pinata_creature(drop),
            pinata_faction: Map.get(config, :gm_faction, 0),
            # Every unit the client is sent carries its model; a pinata sent with
            # DisplayInfo 0 is the leading suspect for the 2026-10-12 crash.
            pinata_display: pinata_display(pinata_creature(drop)),
            created_at: now,
            expires_at: now + config.pinata_lifetime_ms,
            # The members whose client has the pinata unit now (see sync_views/1).
            shown_to: MapSet.new(),
            # GM `:notify` test aid: the drop is never sent as a unit.
            pinata_units: true
          })

        {entry, rr}
      end)

    l = loot(state)
    l = %{l | round_robin: if(party.group_id, do: Map.put(l.round_robin, party.group_id, rr), else: l.round_robin)}

    state =
      if Map.get(config, :pinatas, true) do
        entries = show(state, entries, party.members, Map.get(config, :gm_show, :full))
        put_loot(state, %{l | drops: Enum.reduce(entries, l.drops, &Map.put(&2, &1.id, &1))})
      else
        hand_over(put_loot(state, l), entries)
      end

    for e <- entries do
      :telemetry.execute([:bezgelor, :loot, :drop], %{count: e.drop.count}, %{
        tier: profile.tier,
        source: e.drop.source,
        quality: e.drop.quality,
        creature_id: profile.creature_id,
        zone_id: state.zone_id
      })
    end

    if entries != [] do
      Logger.info(
        "[Loot] #{profile.name || profile.creature_id} (#{profile.tier}, level #{profile.level}) dropped " <>
          Enum.map_join(entries, ", ", &describe(&1.drop)) <> " for #{inspect(party.members)}",
        zone_id: state.zone_id
      )
    end

    state
  end

  # Pinatas off (`BezgelorWorld.Loot.Settings.pinatas?/0`): no pinata unit and
  # no loot notify; each drop goes straight to a party member, in turn by drop
  # (credits are still split between the members near the corpse).
  defp hand_over(state, entries) do
    entries
    |> Enum.with_index()
    |> Enum.reduce(state, fn {entry, i}, state ->
      recipient = Enum.at(entry.members, rem(i, length(entry.members)))

      case deliver(state, entry, recipient, :direct) do
        {:ok, state} ->
          :telemetry.execute([:bezgelor, :loot, :pickup], %{count: entry.drop.count}, %{
            how: :direct,
            quality: entry.drop.quality,
            kind: entry.drop.kind,
            zone_id: state.zone_id
          })

          state

        {:error, reason} ->
          refuse(state, recipient, :direct, reason)
      end
    end)
  end

  @doc """
  GM test aid (`/c loot pinata`): a cash pinata of `amount` copper at the
  player's feet, for the player alone, shown exactly as a kill's drop (the
  same ServerEntityCreate and ServerLootNotify) with the player as the
  notify's owner unit. `mode` narrows it down for a crash hunt: `:full` (as
  a kill drops it: the unit carries its creature's Creature2DisplayInfo),
  `:nodisplay` (the unit with DisplayInfo 0, as pinatas were sent until
  2026-10-13), `:unit` (only the PinataLoot unit), `:notify` (only the
  ServerLootNotify) or `:faction` (the unit carrying the player's faction
  instead of 0). `{reply, state}`.
  """
  @spec gm_pinata(map(), non_neg_integer(), pos_integer(), :full | :nodisplay | :unit | :notify | :faction) ::
          {String.t(), map()}
  def gm_pinata(state, guid, amount, mode \\ :full) do
    case state.entities[guid] do
      %Entity{position: position} = player ->
        config =
          Config.get()
          |> Map.put(:pinatas, true)
          |> Map.put(:gm_show, if(mode in [:faction, :nodisplay], do: :full, else: mode))
          |> Map.put(:gm_no_display, mode == :nodisplay)
          |> Map.put(:gm_faction, if(mode == :faction, do: player_faction(state, player), else: 0))

        party = %{key: {:solo, guid}, group_id: nil, members: [guid], settings: nil}
        source = %{guid: guid, creature_id: 0, position: position}
        profile = %{tier: :gm, creature_id: 0, name: "GM pinata", level: 1}
        drop = %{kind: :cash, item_id: @currency_credits, count: amount, quality: 0, source: :gm}
        {"Dropped a #{amount} copper pinata at your feet (#{mode}).", place_drops(state, party, [drop], source, config, profile)}

      _ ->
        {"You are not in this zone.", state}
    end
  end

  # The Creature2DisplayInfo of a pinata creature (its display group's entry).
  defp pinata_display(creature_id) do
    case BezgelorData.get_creature(creature_id) do
      {:ok, c} -> BezgelorData.Store.display_info_for_group(Map.get(c, :display_group_id, 0))
      _ -> 0
    end
  end

  defp player_faction(state, %Entity{guid: guid} = player) do
    case player.faction do
      f when is_integer(f) and f > 0 -> f
      _ -> char_field(state, guid, :faction_id) || 0
    end
  end

  defp leader_guid(%{settings: %{leader: leader}}) when is_integer(leader), do: EntityId.player(leader)
  defp leader_guid(_party), do: nil

  # The pinatas appear for the `viewers` within view range of them, as any
  # unit does (BezgelorProtocol.CreatureView): one EntityCreate per drop (the
  # same for everyone, encoded once) and one ServerLootNotify per viewer (who
  # may loot what differs). A member further off is sent them when it comes
  # into view (sync_views/1). Returns the entries with `shown_to` filled in.
  # `mode` (GM test aids only): :full, :unit (the units without the notify) or
  # :notify (the notify without the units, to everyone in the party).
  defp show(_state, [], _viewers, _mode), do: []

  defp show(state, entries, viewers, mode) do
    creates = if mode == :notify, do: %{}, else: Map.new(entries, &{&1.id, encode(pinata_create(&1))})
    range = CreatureView.view_range()

    Enum.reduce(viewers, entries, fn guid, entries ->
      case state.player_info[guid] do
        %{connection: c} ->
          seen = if mode == :notify, do: entries, else: Enum.filter(entries, &in_view?(state, guid, &1, range))

          for e <- seen, data = creates[e.id], do: Connection.send_packet(c, :server_entity_create, data)
          if mode != :unit, do: notify(c, seen, guid)

          ids = if mode == :notify, do: MapSet.new(), else: MapSet.new(seen, & &1.id)

          Enum.map(entries, fn e ->
            if MapSet.member?(ids, e.id), do: %{e | shown_to: MapSet.put(e.shown_to, guid)}, else: e
          end)

        _ ->
          entries
      end
    end)
  end

  # One ServerLootNotify per corpse for the `entries` `viewer` is told about.
  defp notify(connection, entries, viewer) do
    entries
    |> Enum.group_by(& &1.owner)
    |> Enum.each(fn {owner, es} ->
      send_packet(connection, %ServerLootNotify{
        owner_unit_id: owner,
        parent_unit_id: 0,
        explosion: false,
        items: Enum.map(es, &loot_item(&1, viewer))
      })
    end)
  end

  defp in_view?(state, guid, entry, range) do
    case state.entities[guid] do
      %Entity{position: p} -> distance(p, entry.position) <= range
      _ -> false
    end
  end

  defp pinata_create(entry) do
    {item_id, count, type} =
      case entry.drop do
        %{kind: :cash, count: amount} -> {@currency_credits, amount, LootItem.type_id(:cash)}
        %{item_id: id, count: n} -> {id, n, LootItem.type_id(:static_item)}
      end

    ServerEntityCreate.pinata_loot(entry.id, %{
      creature_id: entry.pinata_creature,
      faction: Map.get(entry, :pinata_faction, 0),
      display_info: Map.get(entry, :pinata_display, 0),
      item_id: item_id,
      item_count: count,
      loot_type: type,
      position: entry.position
    })
  end

  # The LootItem `viewer` is told about.
  defp loot_item(entry, viewer) do
    {type, item_id} =
      if entry.drop.kind == :cash,
        do: {LootItem.type_id(:cash), @currency_credits},
        else: {LootItem.type_id(:static_item), entry.drop.item_id}

    rolling? = entry.state == :rolling

    %LootItem{
      loot_unit_id: entry.id,
      type: type,
      item_id: item_id,
      amount: entry.drop.count,
      can_loot: entry.state == :open and MapSet.member?(entry.can_loot, viewer),
      # (Not again for a member who has rolled: a fresh notify would reopen its popup.)
      requires_roll:
        rolling? and MapSet.member?(Map.get(entry, :rollers, MapSet.new()), viewer) and
          not Map.has_key?(Map.get(entry, :rolls, %{}), viewer),
      only_master_lootable: entry.state == :master,
      explosion: false,
      roll_time: if(rolling?, do: max(entry.roll_deadline - now(), 0), else: 0),
      master_list: if(entry.state == :master, do: Enum.map(entry.members, &identity/1), else: [])
    }
  end

  defp identity(guid), do: {BezgelorCore.Realm.id(), character_id(guid)}

  # A player's unit id is 0x2000_0000 + its character id (BezgelorCore.EntityId).
  defp character_id(guid), do: if(EntityId.player?(guid), do: guid - EntityId.player(1) + 1, else: 0)

  # ---------------------------------------------------------------------------
  # Requests
  # ---------------------------------------------------------------------------

  @doc """
  A loot message from `guid`'s client: `{:loot_item, loot_unit_id}`,
  `:vacuum`, `{:roll, loot_unit_id, :need | :greed | :pass}` or
  `{:assign, loot_unit_id, character_id}`.
  """
  @spec request(map(), non_neg_integer(), term()) :: map()
  def request(state, guid, {:loot_item, loot_id}) do
    config = Config.get()

    case check_take(state, guid, loot_id, config) do
      {:ok, entry} -> grant(state, entry, guid, :pickup)
      {:error, reason} -> refuse(state, guid, :loot_item, reason)
    end
  end

  def request(state, guid, :vacuum) do
    config = Config.get()

    loot(state).drops
    |> Map.values()
    |> Enum.filter(&(guid in &1.members))
    |> Enum.sort_by(& &1.id)
    |> Enum.reduce(state, fn entry, state ->
      case check_take(state, guid, entry.id, config, :vacuum) do
        {:ok, entry} ->
          grant(state, entry, guid, :vacuum)

        {:error, reason} ->
          Logger.debug("[Loot] vacuum by #{guid} skipped #{entry.id} (#{describe(entry.drop)}): #{inspect(reason)}")
          state
      end
    end)
  end

  def request(state, guid, {:roll, loot_id, action}) do
    with {:ok, entry} <- fetch(state, loot_id),
         true <- guid in entry.members || {:error, :not_in_party},
         need_ok = need_allowed?(state, guid, entry),
         rand = Seed.rand({:roll, entry.creature_id, entry.drop.item_id, Enum.find_index(entry.members, &(&1 == guid))}),
         {:ok, entry, taken} <- Rules.choose(entry, guid, action, need_ok, rand) do
      state = put_drop(state, entry)
      broadcast(state, entry.members, %ServerLootRoll{
        loot_unit_id: entry.id,
        realm_id: BezgelorCore.Realm.id(),
        character_id: character_id(guid),
        item_id: entry.drop.item_id,
        action: taken
      })

      :telemetry.execute([:bezgelor, :loot, :roll], %{count: 1}, %{action: taken, zone_id: state.zone_id})
      Logger.debug("[Loot] #{guid} rolled #{taken} on #{entry.id}")
      if Rules.rolls_complete?(entry), do: resolve_roll(state, entry), else: state
    else
      {:error, reason} -> refuse(state, guid, :roll, reason)
      _ -> refuse(state, guid, :roll, :unknown)
    end
  end

  def request(state, guid, {:assign, loot_id, target_character_id}) do
    config = Config.get()
    target = if is_integer(target_character_id) and target_character_id > 0, do: EntityId.player(target_character_id)

    with {:ok, entry} <- fetch(state, loot_id),
         true <- (entry.state == :master and entry.master == guid) || {:error, :not_master},
         true <- target in entry.members || {:error, :not_in_party},
         true <- eligible?(state, target, entry.position, config.group_range) || {:error, :out_of_range} do
      state = grant(state, entry, target, :master)

      broadcast(state, entry.members, %ServerLootWinner{
        loot_unit_id: entry.id,
        winner: {BezgelorCore.Realm.id(), target_character_id, ServerLootWinner.no_roll()},
        item_id: entry.drop.item_id,
        other_rolls: []
      })

      state
    else
      {:error, reason} -> refuse(state, guid, :assign, reason)
      _ -> refuse(state, guid, :assign, :unknown)
    end
  end

  def request(state, _guid, _other), do: state

  defp check_take(state, guid, loot_id, config, how \\ :pickup) do
    with {:ok, entry} <- fetch(state, loot_id),
         true <- guid in entry.members || {:error, :not_in_party},
         %{ghost: nil} <- state.player_info[guid] || {:error, :not_here},
         %Entity{position: p, health: h} when is_integer(h) and h > 0 <- state.entities[guid] || {:error, :dead},
         true <- in_reach?(entry, p, config, how) || {:error, :out_of_range},
         true <- entry.state == :open || {:error, entry.state},
         true <- MapSet.member?(entry.can_loot, guid) || {:error, :not_yours} do
      {:ok, entry}
    else
      {:error, _} = error -> error
      %{} -> {:error, :dead}
      _ -> {:error, :dead}
    end
  end

  # Within the client's vacuum radius (GameFormula 326, 30 m) of the pinata. A cash pinata
  # is in reach of the Vacuum key anywhere: the client offers the key (CanVacuum) for a
  # lootable cash pinata with no range check, an item only within 30 m (0x1403a64f0:
  # LootItemType 2 skips the GameFormula 326 test 0x14039d230). Refusing cash further off
  # left "V - loot" on screen with nothing the key would take (report 34) until it expired.
  defp in_reach?(%{drop: %{kind: :cash}}, _position, _config, :vacuum), do: true
  defp in_reach?(entry, position, config, _how), do: distance(position, entry.position) <= config.loot_range

  defp fetch(state, loot_id) do
    case Map.fetch(loot(state).drops, loot_id) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :no_such_loot}
    end
  end

  defp need_allowed?(state, guid, %{drop: %{kind: :item, item_id: item_id}}) do
    class = char_field(state, guid, :class)

    case BezgelorData.Loot.gear_item(item_id) do
      nil -> true
      item -> BezgelorData.Loot.usable_by?(item, class)
    end
  end

  defp need_allowed?(_state, _guid, _entry), do: true

  defp refuse(state, guid, what, reason) do
    cid = char_field(state, guid, :id)
    Logger.warning("[Loot] #{what} by #{guid} refused: #{inspect(reason)}", character_id: cid, zone_id: state.zone_id)
    :telemetry.execute([:bezgelor, :loot, :refused], %{count: 1}, %{what: what, reason: reason})
    state
  end

  # ---------------------------------------------------------------------------
  # Granting
  # ---------------------------------------------------------------------------

  # Give a drop to `recipient` and remove its pinata.
  defp grant(state, entry, recipient, how) do
    case deliver(state, entry, recipient, how) do
      {:ok, state} ->
        state = remove_drop(state, entry.id)

        # "X looted Y" for the others first: the client builds it from its loot
        # entry (FUN_1403db1f0), which the grant then removes.
        notification = %ServerLootNotification{
          loot_unit_id: entry.id,
          item_id: if(entry.drop.kind == :cash, do: @currency_credits, else: entry.drop.item_id),
          amount: entry.drop.count,
          looter_unit_id: recipient,
          type: if(entry.drop.kind == :cash, do: LootItem.type_id(:cash), else: LootItem.type_id(:static_item))
        }

        broadcast(state, entry.members -- [recipient], notification)

        broadcast(state, entry.members, %ServerLootGrant{
          owner_unit_id: entry.owner,
          looter_unit_id: recipient,
          item: %{loot_item(entry, recipient) | can_loot: true}
        })

        # The owner's last drop is gone: tell the client its loot manager has
        # nothing left for that corpse, or the loot 'v' beacon stays on
        # (bez-3wt; the client only clears it on ServerLootRemove — see the
        # ServerLootRemove doc, and despawn/1 for the matching case).
        if Enum.any?(Map.values(loot(state).drops), &(&1.owner == entry.owner)) do
          state
        else
          broadcast(state, entry.members, %ServerLootRemove{owner_unit_id: entry.owner})
          state
        end

      {:error, reason} ->
        refuse(state, recipient, how, reason)
    end
  end

  # Credits: split between the party members near the pinata.
  defp deliver(state, %{drop: %{kind: :cash, count: amount}} = entry, recipient, how) do
    config = Config.get()
    sharers = Enum.filter(entry.members, &(&1 == recipient or eligible?(state, &1, entry.position, config.group_range)))
    sharers = if recipient in sharers, do: sharers, else: [recipient | sharers]
    share = div(amount, length(sharers))
    remainder = amount - share * length(sharers)

    Enum.each(sharers, fn guid ->
      give_credits(state, guid, if(guid == recipient, do: share + remainder, else: share), entry, how)
    end)

    {:ok, state}
  end

  defp deliver(state, %{drop: %{kind: :item, item_id: item_id, count: count, quality: _q}} = entry, recipient, how) do
    with %{character: %{id: cid} = character, connection: conn} <- state.player_info[recipient] do
      # Crafting materials go to the supply satchel while it has room (retail:
      # gathering and looting fill the satchel); the rest to the bags.
      {count, satchel_packets} = to_satchel(cid, item_id, count, Map.get(entry.drop, :source))
      Enum.each(satchel_packets, &send_packet(conn, &1))
      model = BezgelorWorld.Inventory.load(cid)

      result =
        with true <- count > 0 || :satchel,
             {:ok, model} <- BezgelorWorld.Inventory.create(model, item_id, count, :loot),
             {:ok, packets} <-
               BezgelorWorld.Inventory.commit(model,
                 reason: if(Map.get(entry.drop, :source) == :harvest, do: :harvest, else: :loot),
                 # The client is told now; the bags are written behind (bez-7pn).
                 write_behind: true
               ) do
          Enum.each(packets, &send_packet(conn, &1))
          :bag
        end

      result = if result == :satchel, do: :bag, else: result

      case result do
        :bag ->
          log_item(state, character, entry, how)
          # Inventory.commit emitted item.acquired (source loot): achievements count it.
          GenServer.cast(self(), {:quest_event, recipient, {:items_changed, [item_id]}})
          {:ok, state}

        {:error, :item_inventory_full} ->
          overflow(state, character, entry, how)

        error ->
          {:error, {:inventory, error}}
      end
    else
      _ -> {:error, :not_here}
    end
  end

  # Put what fits of a material in the satchel: `{left_for_bags, packets}`.
  defp to_satchel(cid, item_id, count, source) do
    alias BezgelorWorld.SupplySatchel

    # Not a material: no satchel to read.
    satchel = if SupplySatchel.material_id(item_id), do: SupplySatchel.load(cid), else: %{}

    case SupplySatchel.add(satchel, item_id, count) do
      {_, 0, _} ->
        {count, []}

      {satchel2, added, rest} ->
        packets = SupplySatchel.save(cid, satchel, satchel2, write_behind: true)
        BezgelorWorld.EconomyEvents.items(cid, [{item_id, added}], if(source == :harvest, do: :harvest, else: :loot))
        {rest, packets}
    end
  rescue
    error ->
      Logger.warning("[Loot] Satchel for #{cid} failed: #{Exception.message(error)}")
      {count, []}
  end

  # Bags full: the item comes by mail.
  defp overflow(state, character, %{drop: %{item_id: item_id, count: count, quality: _q}} = entry, how) do
    case BezgelorWorld.Mail.send_system(character.id,
           sender: {:name, "Loot"},
           subject: "Loot: your bags were full",
           message: "This was waiting for you when your bags were full.",
           items: [{item_id, count}],
           source: "loot"
         ) do
      {:ok, _mail} ->
        Logger.info("[Loot] #{character.name}'s bags are full: item #{item_id} x#{count} sent by mail",
          character_id: character.id
        )

        :telemetry.execute([:bezgelor, :loot, :overflow], %{count: count}, %{item_id: item_id})
        # Counted (item.acquired, source loot) when the mail is taken (Mail.take_attachment).
        log_item(state, character, entry, {:mail, how})
        {:ok, state}

      {:error, reason} ->
        {:error, {:mail, reason}}
    end
  end

  defp give_credits(_state, _guid, 0, _entry, _how), do: :ok

  defp give_credits(state, guid, amount, entry, how) do
    with %{character: %{id: cid} = character, connection: conn} <- state.player_info[guid] do
      # The new total is told now; the credits are written behind (bez-7pn).
      case BezgelorDb.Inventory.add_currency_behind(cid, :gold, amount) do
        {:ok, gold} ->
          BezgelorWorld.EconomyEvents.currency(cid, @currency_credits, amount, gold, :loot)
          send_packet(conn, %ServerChannelUpdateLoot{currency_id: @currency_credits, amount: amount})
          send_packet(conn, ServerCombatReward.currency(@currency_credits, gold))

          DropLog.record(%{
            character_id: cid,
            character_name: Map.get(character, :name),
            item_id: nil,
            count: 0,
            quality: 0,
            credits: amount,
            creature_id: entry.creature_id,
            zone_id: state.zone_id,
            how: how
          })

        error ->
          Logger.warning("[Loot] Credits for #{guid} not added: #{inspect(error)}", character_id: cid)
      end
    end

    :ok
  end

  defp log_item(state, character, entry, how) do
    Logger.info(
      "[Loot] #{Map.get(character, :name)} got #{describe(entry.drop)} (#{inspect(how)})",
      character_id: character.id,
      zone_id: state.zone_id
    )

    DropLog.record(%{
      character_id: character.id,
      character_name: Map.get(character, :name),
      item_id: entry.drop.item_id,
      count: entry.drop.count,
      quality: entry.drop.quality,
      credits: 0,
      creature_id: entry.creature_id,
      zone_id: state.zone_id,
      how: how
    })
  end

  # ---------------------------------------------------------------------------
  # Rolls
  # ---------------------------------------------------------------------------

  defp resolve_roll(state, entry) do
    {winner, rolls} = Rules.decide(entry, Seed.rand({:decide, entry.creature_id, entry.drop.item_id}))

    encoded = fn {guid, action, value} ->
      v = if action == :pass, do: 0, else: ServerLootWinner.roll_value(action, value)
      {BezgelorCore.Realm.id(), character_id(guid), v}
    end

    # The roll list: every Need and Greed, the winner's own included. The client prints a roll
    # (LootRoll) only for the entries of this list; the winner field fires LootRollWon, which
    # carries no value (FUN_1403db610), so without its own entry the winner never sees their
    # number. A pass was already announced by ServerLootRoll and is not a roll: listed, it would
    # print as a Greed of 0.
    listed = rolls |> Enum.reject(&(elem(&1, 1) == :pass)) |> Enum.map(encoded)

    case winner do
      nil ->
        # Everyone passed: free for all.
        broadcast(state, entry.members, %ServerLootWinner{
          loot_unit_id: entry.id,
          winner: {0, 0, 0},
          item_id: entry.drop.item_id,
          other_rolls: listed
        })

        :telemetry.execute([:bezgelor, :loot, :winner], %{count: 1}, %{outcome: :all_passed})
        roll_event(state, entry, nil, rolls)
        to_ffa(state, entry)

      guid ->
        won = Enum.find(rolls, &(elem(&1, 0) == guid))

        broadcast(state, entry.members, %ServerLootWinner{
          loot_unit_id: entry.id,
          winner: encoded.(won),
          item_id: entry.drop.item_id,
          other_rolls: listed
        })

        :telemetry.execute([:bezgelor, :loot, :winner], %{count: 1}, %{outcome: :won})
        roll_event(state, entry, guid, rolls)
        Logger.info("[Loot] #{guid} won #{describe(entry.drop)} (#{elem(won, 1)} #{elem(won, 2)})")
        entry = %{entry | state: :open, can_loot: MapSet.new([guid])}
        state = put_drop(state, entry)
        grant(state, entry, guid, :roll)
    end
  end

  # loot.roll on the event stream: the winner is the actor, every roller a participant.
  defp roll_event(state, entry, winner, rolls) do
    Bezgelor.Events.emit(:loot_roll, %{
      character_id: winner && character_id(winner),
      participant_character_ids: rolls |> Enum.map(&character_id(elem(&1, 0))) |> Enum.reject(&(&1 == 0)),
      item_id: entry.drop.item_id,
      quality: entry.drop.quality,
      rolls: Enum.map(rolls, fn {_guid, action, value} -> [action, value] end),
      world_id: state.zone_id,
      instance_id: state.instance_id
    })
  end

  # The drop becomes free for all in its party.
  defp to_ffa(state, entry) do
    entry = %{entry | state: :open, can_loot: MapSet.new(entry.members), ffa_at: nil, master: nil}
    state = put_drop(state, entry)

    for guid <- entry.members, %{connection: c} <- [state.player_info[guid]] do
      # A fresh notify takes it out of the client's master list; CanLoot lets it be taken.
      send_packet(c, %ServerLootNotify{owner_unit_id: entry.owner, items: [loot_item(entry, guid)]})
      send_packet(c, %ServerLootCanLoot{loot_unit_id: entry.id})
    end

    state
  end

  # ---------------------------------------------------------------------------
  # Lifecycle
  # ---------------------------------------------------------------------------

  @doc """
  Each second: rolls whose time is up, free-for-all timers, expired pinatas,
  the pinatas each member is near enough to see (`sync_views/1`), lapsed tags.
  """
  @spec tick(map(), integer()) :: map()
  def tick(state, now) do
    l = loot(state)

    state =
      if map_size(l.drops) == 0 do
        state
      else
        l.drops
        |> Map.values()
        |> Enum.reduce(state, fn entry, state ->
          case Map.get(loot(state).drops, entry.id) do
            nil -> state
            entry -> tick_drop(state, entry, now)
          end
        end)
        |> sync_views()
      end

    expire_tags(state, now)
  end

  # A pinata is a unit like any other: a member who moves out of view range of
  # it (CreatureView's forget range, 220 units) is sent ServerEntityDestroy, and
  # it is sent again (EntityCreate and its ServerLootNotify) when the member
  # comes back within view range (200 units), as creatures are. The client
  # offers the Vacuum key for a lootable cash pinata it knows at any distance
  # (0x1403a64f0, called for every unit it has from 0x140459330): without this a
  # player who walked off from a drop kept "V - loot" on screen until the
  # pinata expired (bez-6a1). docs/research/2026-10-21-vacuum-prompt.md.
  defp sync_views(state) do
    view = CreatureView.view_range()
    forget = CreatureView.forget_range()

    loot(state).drops
    |> Map.values()
    |> Enum.filter(&Map.get(&1, :pinata_units, true))
    |> Enum.reduce(state, fn entry, state ->
      shown = Map.get(entry, :shown_to, MapSet.new())
      now_shown = Enum.reduce(entry.members, shown, &sync_view(state, entry, &1, &2, view, forget))
      if now_shown == shown, do: state, else: put_drop(state, Map.put(entry, :shown_to, now_shown))
    end)
  end

  defp sync_view(state, entry, guid, shown, view, forget) do
    seen? = MapSet.member?(shown, guid)

    case {state.player_info[guid], state.entities[guid]} do
      {%{connection: c}, %Entity{position: p}} ->
        d = distance(p, entry.position)

        cond do
          seen? and d > forget ->
            send_packet(c, %ServerEntityDestroy{guid: entry.id})
            MapSet.delete(shown, guid)

          not seen? and d <= view ->
            Connection.send_packet(c, :server_entity_create, encode(pinata_create(entry)))
            notify(c, [entry], guid)
            MapSet.put(shown, guid)

          true ->
            shown
        end

      _ ->
        MapSet.delete(shown, guid)
    end
  end

  defp tick_drop(state, %{state: :rolling} = entry, now) do
    if now >= entry.roll_deadline or Rules.rolls_complete?(entry),
      do: resolve_roll(state, entry),
      else: state
  end

  defp tick_drop(state, entry, now) do
    cond do
      now >= entry.expires_at -> despawn(state, entry)
      entry.ffa_at && now >= entry.ffa_at -> to_ffa(state, entry)
      true -> state
    end
  end

  defp despawn(state, entry) do
    state = remove_drop(state, entry.id)
    broadcast(state, entry.members, %ServerEntityDestroy{guid: entry.id})

    unless Enum.any?(Map.values(loot(state).drops), &(&1.owner == entry.owner)),
      do: broadcast(state, entry.members, %ServerLootRemove{owner_unit_id: entry.owner})

    :telemetry.execute([:bezgelor, :loot, :despawn], %{count: 1}, %{zone_id: state.zone_id})
    Logger.debug("[Loot] Pinata #{entry.id} (#{describe(entry.drop)}) expired")
    state
  end

  # A tag lapses when its creature is out of combat (evaded, reset) or gone.
  defp expire_tags(state, now) do
    tags = loot(state).tags

    if map_size(tags) == 0 do
      state
    else
      Enum.reduce(Map.keys(tags), state, fn guid, state ->
        case Creatures.get(state.zone_creatures, guid, now) do
          %{ai: ai} -> if AI.in_combat?(ai), do: state, else: clear_tag(state, guid)
          _ -> clear_tag(state, guid)
        end
      end)
    end
  end

  @doc """
  `guid` left the zone (logout, teleport): its open rolls are passes, drops
  it alone could take (round robin) or assign (master) become free for all,
  and its tags lapse.
  """
  @spec left(map(), non_neg_integer()) :: map()
  def left(state, guid) do
    # Its client has no pinata units any more (introduce/3 sends them again).
    l = loot(state)
    drops = Map.new(l.drops, fn {id, e} -> {id, Map.update(e, :shown_to, MapSet.new(), &MapSet.delete(&1, guid))} end)
    state = put_loot(state, %{l | drops: drops})

    state =
      loot(state).drops
      |> Map.values()
      |> Enum.filter(&(guid in &1.members))
      |> Enum.reduce(state, fn entry, state ->
        cond do
          entry.state == :rolling ->
            entry = Rules.remove_roller(entry, guid)
            state = put_drop(state, entry)
            if Rules.rolls_complete?(entry), do: resolve_roll(state, entry), else: state

          entry.state == :master and entry.master == guid ->
            to_ffa(state, entry)

          entry.state == :open and entry.can_loot == MapSet.new([guid]) and length(entry.members) > 1 ->
            to_ffa(state, entry)

          true ->
            state
        end
      end)

    tags = for {c, {^guid, _}} <- loot(state).tags, do: c
    Enum.reduce(tags, state, &clear_tag(&2, &1))
  end

  @doc """
  A player entered: it sees its party's pinatas within view range (the others
  as it comes near them, `tick/2`).
  """
  @spec introduce(map(), non_neg_integer(), pid()) :: map()
  def introduce(state, guid, connection) do
    range = CreatureView.view_range()

    entries =
      for {_, e} <- loot(state).drops,
          guid in e.members,
          Map.get(e, :pinata_units, true),
          in_view?(state, guid, e, range),
          do: e

    for e <- entries do
      Connection.send_packet(connection, :server_entity_create, encode(pinata_create(e)))
    end

    notify(connection, entries, guid)

    Enum.reduce(entries, state, fn e, state ->
      put_drop(state, Map.update(e, :shown_to, MapSet.new([guid]), &MapSet.put(&1, guid)))
    end)
  end

  @doc "The instance's drops and tags, for the portal."
  @spec list(map()) :: %{drops: [map()], tags: map()}
  def list(state) do
    l = loot(state)
    %{drops: l.drops |> Map.values() |> Enum.sort_by(& &1.created_at), tags: l.tags}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A field of a player's character (a map in tests, a Character struct in play).
  defp char_field(state, guid, key) do
    case state.player_info[guid] do
      %{character: character} when is_map(character) -> Map.get(character, key)
      _ -> nil
    end
  end

  defp put_drop(state, entry), do: put_loot(state, %{loot(state) | drops: Map.put(loot(state).drops, entry.id, entry)})
  defp remove_drop(state, id), do: put_loot(state, %{loot(state) | drops: Map.delete(loot(state).drops, id)})

  defp pinata_creature(%{kind: :cash, count: amount}), do: BezgelorData.Loot.cash_pinata_creature(amount)

  defp pinata_creature(%{item_id: item_id}) do
    case BezgelorData.get_item(item_id) do
      {:ok, item} -> BezgelorData.Loot.pinata_creature(item)
      _ -> BezgelorData.Loot.pinata_creature(%{})
    end
  end

  defp scatter({x, y, z}, radius) do
    angle = :rand.uniform() * 2 * :math.pi()
    r = radius * :math.sqrt(:rand.uniform())
    {x + r * :math.cos(angle), y, z + r * :math.sin(angle)}
  end

  defp scatter(position, _radius), do: position

  defp describe(%{kind: :cash, count: n}), do: "#{n} copper"
  defp describe(%{item_id: id, count: 1, quality: q}), do: "item #{id} (q#{q})"
  defp describe(%{item_id: id, count: n, quality: q}), do: "item #{id} x#{n} (q#{q})"

  defp broadcast(state, guids, %module{} = packet) do
    data = encode(packet)

    for guid <- guids, %{connection: c} <- [state.player_info[guid]],
        do: Connection.send_packet(c, module.opcode(), data)

    :ok
  end

  defp send_packet(connection, %module{} = packet),
    do: Connection.send_packet(connection, module.opcode(), encode(packet))

  defp encode(%module{} = packet) do
    {:ok, writer} = module.write(packet, PacketWriter.new())
    PacketWriter.to_binary(writer)
  end

  defp distance({x1, y1, z1}, {x2, y2, z2}),
    do: :math.sqrt((x1 - x2) * (x1 - x2) + (y1 - y2) * (y1 - y2) + (z1 - z2) * (z1 - z2))

  defp distance(_, _), do: :infinity

  defp now, do: System.monotonic_time(:millisecond)
end
