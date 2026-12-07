defmodule BezgelorWorld.Zone.Creatures do
  @moduledoc """
  The creatures of one zone instance: spawns, health, AI and respawns.

  Owned by `BezgelorWorld.Zone.Instance` and only used inside its process, so
  a cast, the creatures it hits and the players they fight are one consistent
  snapshot (NexusForever's per-map ownership). This replaces the global
  CreatureManager process; `BezgelorWorld.CreatureManager` remains as a thin
  API that finds a world's zone instance.

  Side effects stay where the old manager had them: packets go straight to the
  creature's viewers (`BezgelorWorld.CreatureViewers`), and respawn timers are
  messages to the calling process (`{:respawn_creature, guid}`), which is the
  zone instance.
  """

  require Logger

  alias BezgelorCore.{AI, CreatureTemplate, Entity, Spline}
  alias BezgelorData.Store
  alias BezgelorProtocol.CreatureMovement
  alias BezgelorWorld.{CreatureViewers, WorldManager}
  alias BezgelorWorld.Spell.{AuraPackets, Auras, InterruptArmor}
  alias BezgelorWorld.Zone.{CorpseFall, CreatureActivity, CreatureCombat, SpawnOverlap}

  @type creature_state :: %{
          entity: Entity.t(),
          template: CreatureTemplate.t(),
          ai: AI.t(),
          spawn_position: {float(), float(), float()},
          respawn_timer: reference() | nil,
          world_id: non_neg_integer() | nil
        }

  @type t :: %__MODULE__{
          world_id: non_neg_integer() | nil,
          creatures: %{non_neg_integer() => creature_state()},
          loaded: boolean()
        }

  defstruct world_id: nil, creatures: %{}, loaded: false, aura_holders: MapSet.new()

  @doc "No creatures yet, for `world_id`."
  @spec new(non_neg_integer() | nil) :: t()
  def new(world_id), do: %__MODULE__{world_id: world_id}

  # -- spawning -------------------------------------------------------------------

  @doc """
  Spawn the world's static creature spawns (once). Returns how many spawned.

  Options (instanced maps, BezgelorWorld.Instances): `spawns:` a list of spawn
  definitions to use instead of the world's (an instance's own spawns),
  `exclude:` Creature2 ids not to spawn (encounters already defeated in a
  saved instance), `entity_types:` `%{creature_id => entity_type}` to send those creatures as
  instead of their spawns' (`InstanceHooks`' NPE turret workaround).
  """
  @spec load_spawns(t(), keyword()) :: {non_neg_integer(), t()}
  def load_spawns(cs, opts \\ [])
  def load_spawns(%__MODULE__{loaded: true} = cs, _opts), do: {0, cs}

  def load_spawns(%__MODULE__{} = cs, opts) when is_list(opts) do
    case Keyword.fetch(opts, :spawns) do
      {:ok, spawns} ->
        spawns = BezgelorWorld.Quest.ChecklistIndex.assign(spawns)
        spawns = spawns |> mark_harvest_units() |> excluding(opts[:exclude]) |> with_entity_types(opts[:entity_types])
        {count, cs} = spawn_from_definitions(cs, spawns)
        Logger.info("Loaded #{count} instance spawns for world #{cs.world_id}")
        {count, %{cs | loaded: true}}

      :error ->
        load_world_spawns(cs, opts[:exclude], opts[:entity_types])
    end
  end

  defp excluding(spawns, nil), do: spawns

  defp excluding(spawns, exclude),
    do: Enum.reject(spawns, &MapSet.member?(exclude, &1.creature_id))

  defp with_entity_types(spawns, nil), do: spawns
  defp with_entity_types(spawns, types) when map_size(types) == 0, do: spawns

  defp with_entity_types(spawns, types) do
    Enum.map(spawns, fn s ->
      case Map.fetch(types, s.creature_id) do
        {:ok, type} -> Map.put(s, :entity_type, type)
        :error -> s
      end
    end)
  end

  defp load_world_spawns(%__MODULE__{world_id: world_id} = cs, exclude, entity_types) do
    case world_spawn_defs(world_id) do
      {:ok, defs, designed} ->
        # A designed spawn on a captured one of its creature, or a capture twice, would be two
        # units in one place (SpawnOverlap): the data test keeps the files clean, this is the net.
        {defs, overlaps} = SpawnOverlap.reject_overlapping(defs)

        for {kept, dropped, distance} <- overlaps do
          Logger.warning(
            "[Spawns] world #{world_id}: creature #{dropped.creature_id} spawned twice " <>
              "(#{Float.round(distance, 3)} m apart, #{if(dropped[:designed], do: "designed", else: "captured")} one dropped)",
            creature_id: kept.creature_id
          )
        end

        spawns = defs |> excluding(exclude) |> with_entity_types(entity_types)

        {count, cs} = spawn_from_definitions(cs, spawns)
        cs = spawn_harvest_companions(cs, spawns)

        Logger.info(
          "Loaded #{count} creature spawns for world #{world_id} (#{length(designed)} designed)"
        )

        {count, %{cs | loaded: true}}

      :error ->
        Logger.debug("No spawn data found for world #{world_id}")
        {0, %{cs | loaded: true}}
    end
  end

  @doc """
  Every spawn definition of the open world `world_id` as the zone spawns it, before the
  overlap check: the captured creatures, the object spawns that become units
  (collectables, mailboxes, Transmat Terminals, portals, nodes, crafting stations) and the
  designed spawns. `{:ok, defs, designed}` (`designed` is the designed ones alone), or
  `:error` when the world has no spawn data.
  """
  @spec world_spawn_defs(non_neg_integer()) :: {:ok, [map()], [map()]} | :error
  def world_spawn_defs(world_id) do
    case Store.get_creature_spawns(world_id) do
      {:ok, zone_data} ->
        designed =
          BezgelorWorld.DesignedSpawns.for_world(world_id) ++
            BezgelorWorld.PropBindings.designed_spawns(world_id) ++
            BezgelorWorld.Zone.Lifts.spawn_defs(world_id)

        # Checklist units without a captured QuestChecklistIdx get distinct ones.
        defs =
          (zone_data.creature_spawns ++ collectables(zone_data) ++ designed)
          |> mark_harvest_units()
          |> BezgelorWorld.Quest.ChecklistIndex.assign()
          # Captured units moved where a player can reach them (bez-in1x).
          |> BezgelorWorld.DesignedSpawns.apply_moves(world_id)

        # Captured units on a world prop the capture didn't bind them to (BezgelorWorld.PropBindings).
        {:ok, BezgelorWorld.PropBindings.apply(defs, world_id), designed}

      :error ->
        :error
    end
  end

  # CollectableUnit (entity type 8) object spawns that aren't creature spawns
  # too: quest objects to gather from, such as the 23 Exile Supply Crates
  # (12919) of "Scattered Supplies" in Northern Wilds. They share the creature
  # entity model (NexusForever CollectableUnitEntityModel) and are activated
  # like any quest object. MailBox objects (entity type 12) are spawned the same
  # way: the player interacts with them (mail, `BezgelorWorld.Mail`), and
  # ServerEntityCreate writes them with their own model (just the creature id).
  # BindPoint objects (entity type 19, the Transmat Terminals) are spawned the
  # same way: the player binds to them (`BezgelorWorld.BindPoint`).
  # Other object-only types (portals) have models of their own and stay unspawned.
  # Platforms are spawned only where the zone moves them (BezgelorWorld.Zone.Lifts), except the
  # open-state props (`@open_state_props`).
  # Doors stay unspawned too, except the ones a script opens (`@scripted_doors`): a door is
  # shut on spawn (StandState State0) and the client blocks the way where the door's world
  # prop stands (its ActivePropId) until a unit of the door says open, so a door nothing
  # opens would close its place for good.
  @collectable_unit 8
  @mailbox 12
  @bind_point 19
  # HarvestUnit objects (entity type 5): gathering nodes (mining, survivalist,
  # relic hunter, farming) and quest objects to destroy, such as the Fallen
  # Trees of "A Fiery Escape" (BezgelorWorld.Zone.Harvest).
  @harvest_unit 5
  # InstancePortal objects (entity type 14): the way into an instanced map
  # (Stormtalon's Lair's in Galeras) or out of it (BezgelorWorld.Instances).
  @instance_portal 14
  @door 4
  # Door units a script opens: the Icefury Fence Door (16799), opened by the Barrier Control
  # Panel (BezgelorWorld.Scripts.CampIcefuryBarrier), and the Cage Doors of Grimveil Enclave
  # (31974, "Information Extraction" 6660), opened by their own activation
  # (BezgelorWorld.Scripts.GrimveilCageDoors).
  @scripted_doors [16_799, 31_974]
  @platform 11
  # Platform units that are a world prop's open look: Creature2 26859 "Q5866 - Gate - Levian Bay -
  # ACT III", the gate in front of the Exile transport ship of "A Daring Escape" (5866). The unit
  # stands on the gate's map prop (ActivePropId 1156734) and its Creature2 row puts
  # AP_State1_Idle (ModelSequence 1120) first in its animation priority with no prerequisite, so
  # the client plays the gate model's open frames for it (WildStar64.exe 0x14046c700 picks that
  # sequence, 0x14046e720 plays it); without the unit the client keeps the map's own prop, shut.
  # Who sees it is a quest gate (`BezgelorWorld.Zone.VisibilityGates`): the unit is the gate open.
  @open_state_props [26_859]
  @plain_object_types [@mailbox, @bind_point, @instance_portal, @harvest_unit]
  # A harvest node's creature has no activate spell in the client's tables
  # (Creature2 spell4IdActivate00 = 0), so the client builds no "F" entry for it.
  # An invisible unit carrying the generic Activate spell (1817) is spawned on
  # the node, as the house door and the exit pad are (creature 6153).
  @harvest_companion 6_153
  @invisible_display 21_780

  # Creature spawns can carry the same Creature2 harvesting metadata as object
  # spawns. The harvesting table is authoritative: send those units to the
  # client as HarvestUnit (5), otherwise the client treats ore/relic nodes as
  # ordinary attackable NonPlayer creatures and the gather interaction never
  # becomes available. This also covers duplicate object spawns filtered by
  # collectables/1 because their creature-spawn counterpart is retained.
  defp mark_harvest_units(spawns) do
    Enum.map(spawns, fn spawn ->
      if BezgelorData.Tradeskills.harvest_node(spawn.creature_id) do
        Map.put(spawn, :entity_type, @harvest_unit)
      else
        spawn
      end
    end)
  end

  defp collectables(zone_data) do
    known =
      MapSet.new(zone_data.creature_spawns, fn s -> {s.creature_id, rounded(s.position)} end)

    for s <- Map.get(zone_data, :object_spawns, []),
        Map.get(s, :entity_type) in [
          @collectable_unit,
          @mailbox,
          @bind_point,
          @instance_portal,
          @harvest_unit
        ] or
          scripted_door?(s) or crafting_station?(s) or open_state_prop?(s),
        not MapSet.member?(known, {s.creature_id, rounded(s.position)}),
        do: plain(s)
  end

  defp plain(s) do
    cond do
      crafting_station?(s) -> Map.put(s, :plain, true)
      # Kept where the map's prop stands, as the lifts are: not lowered onto the terrain.
      open_state_prop?(s) -> Map.merge(s, %{plain: true, keep_height: true})
      true -> s
    end
  end

  defp scripted_door?(%{entity_type: @door, creature_id: id}), do: id in @scripted_doors
  defp scripted_door?(_), do: false

  defp open_state_prop?(%{entity_type: @platform, creature_id: id}), do: id in @open_state_props
  defp open_state_prop?(_), do: false

  # Crafting stations (Simple objects, entity type 10, whose creature has a
  # Creature2.tradeSkillIdStation: the Crafting Stations and Cooking Grills of the
  # cities and hubs): the client opens its crafting windows near one and names it
  # in its craft messages (BezgelorWorld.Crafting).
  defp crafting_station?(%{entity_type: 10, creature_id: id}),
    do: BezgelorData.Tradeskills.station(id) != nil

  defp crafting_station?(_), do: false

  defp rounded(position), do: Enum.map(position, &Float.round(&1 / 1, 1))

  @doc "Spawn the creatures of one area of the world."
  @spec load_area_spawns(t(), non_neg_integer()) :: {non_neg_integer(), t()}
  def load_area_spawns(%__MODULE__{} = cs, area_id) do
    cs.world_id
    |> Store.get_spawns_in_area(area_id)
    |> then(&spawn_from_definitions(cs, &1))
  end

  @doc "Spawn a creature from a CreatureTemplate (test templates, encounter adds)."
  @spec spawn(t(), non_neg_integer(), {float(), float(), float()}) ::
          {{:ok, non_neg_integer()} | {:error, term()}, t()}
  def spawn(%__MODULE__{} = cs, template_id, position) do
    case CreatureTemplate.get(template_id) do
      nil ->
        {{:error, :template_not_found}, cs}

      template ->
        guid = WorldManager.generate_guid(:creature)

        entity = %Entity{
          guid: guid,
          type: :creature,
          name: template.name,
          display_info: template.display_info,
          faction: faction_to_int(template.faction),
          level: template.level,
          position: position,
          creature_id: template_id,
          health: template.max_health,
          max_health: template.max_health
        }

        creature_state = %{
          entity: entity,
          template: template,
          ai: AI.new(position),
          spawn_position: position,
          incarnation: System.unique_integer([:positive, :monotonic]),
          respawn_timer: nil,
          world_id: cs.world_id
        }

        Logger.debug("Spawned creature #{template.name} (#{guid}) at #{inspect(position)}")
        {{:ok, guid}, put(cs, creature_state)}
    end
  end

  @doc """
  Spawn a creature of Creature2 `spawn_def.creature_id` at `spawn_def.position`
  (`[x, y, z]`), built from the game data like the world's static spawns
  (scripted adds, world bosses). `respawn_time_ms` 0 (the default) means it
  doesn't come back after death. Other spawn_def keys as static spawns:
  `faction1`, `faction2`, `entity_type`, `stat_overrides`, `rotation`.
  """
  @spec spawn_dynamic(t(), map()) :: {{:ok, non_neg_integer()} | {:error, term()}, t()}
  def spawn_dynamic(%__MODULE__{} = cs, spawn_def) do
    spawn_def = Map.merge(%{respawn_time_ms: 0, entity_type: 0}, spawn_def)

    case spawn_creature_from_def(spawn_def, cs.world_id) do
      {:ok, creature_state} ->
        # Static entities (doors, objects) don't wander; scripted units stand
        # still until their script moves them.
        creature_state = %{
          creature_state
          | ai: AI.new(creature_state.spawn_position, wander_enabled: false)
        }

        {{:ok, creature_state.entity.guid}, put(cs, creature_state)}

      {:error, reason} ->
        {{:error, reason}, cs}
    end
  end

  @doc """
  Remove a creature for good (a script despawn, a dismissed pet): its viewers are sent
  ServerEntityDestroy and forget it, its respawn timer is cancelled.
  """
  @spec remove(t(), non_neg_integer()) :: t()
  def remove(%__MODULE__{} = cs, guid) do
    case Map.pop(cs.creatures, guid) do
      {nil, _} ->
        cs

      {creature_state, creatures} ->
        if creature_state.respawn_timer, do: Process.cancel_timer(creature_state.respawn_timer)

        data = encode_packet(%BezgelorProtocol.Packets.World.ServerEntityDestroy{guid: guid})

        for pid <- CreatureViewers.viewers(guid) do
          BezgelorProtocol.Connection.send_packet(pid, :server_entity_destroy, data)
          send(pid, {:forget_creature, guid})
          CreatureViewers.remove(guid, pid)
        end

        %{cs | creatures: creatures, aura_holders: MapSet.delete(cs.aura_holders, guid)}
    end
  end

  # -- reads ----------------------------------------------------------------------

  @doc "A creature, at where it is now, or nil."
  @spec get(t(), non_neg_integer(), integer()) :: creature_state() | nil
  def get(%__MODULE__{} = cs, guid, now) do
    case Map.get(cs.creatures, guid) do
      nil -> nil
      creature_state -> at_current_position(creature_state, now)
    end
  end

  @doc "Every creature (as stored)."
  @spec list(t()) :: [creature_state()]
  def list(%__MODULE__{} = cs), do: Map.values(cs.creatures)

  @doc "How many creatures."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{} = cs), do: map_size(cs.creatures)

  @doc """
  Live creatures within range of a position, where they are now. With
  `include_dead`, corpses too: a dead creature stays visible until it respawns
  (NexusForever keeps dead units on the map), so player views want them while
  spells don't.
  """
  @spec in_range(t(), {float(), float(), float()}, float(), boolean(), integer()) ::
          [creature_state()]
  def in_range(%__MODULE__{} = cs, position, range, include_dead, now) do
    for {_guid, creature_state} <- cs.creatures,
        include_dead or not AI.dead?(creature_state.ai),
        not Map.get(creature_state, :despawned, false),
        creature_state = at_current_position(creature_state, now),
        AI.distance(creature_state.entity.position, position) <= range,
        do: creature_state
  end

  @doc "Guids on the threat list of a creature in combat (players in combat)."
  @spec engaged(t()) :: MapSet.t(non_neg_integer())
  def engaged(%__MODULE__{} = cs) do
    for {_guid, %{ai: %{state: :combat, threat_table: threat}}} <- cs.creatures,
        {target, _} <- threat,
        into: MapSet.new(),
        do: target
  end

  @doc "Is the creature alive (targetable)?"
  @spec targetable?(t(), non_neg_integer()) :: boolean()
  def targetable?(%__MODULE__{} = cs, guid) do
    case Map.get(cs.creatures, guid) do
      nil -> false
      %{ai: ai} -> AI.targetable?(ai)
    end
  end

  @doc "Replace a creature's state with `fun.(state)` (no-op for unknown guids)."
  @spec update(t(), non_neg_integer(), (creature_state() -> creature_state())) :: t()
  def update(%__MODULE__{} = cs, guid, fun) do
    case Map.fetch(cs.creatures, guid) do
      {:ok, creature_state} -> put(cs, fun.(creature_state))
      :error -> cs
    end
  end

  # -- damage and death -------------------------------------------------------------

  @doc """
  Heal a living creature by `amount` (a Heal effect on a friendly unit: the
  Combat Training Room's M.A.C.), up to its maximum, and tell its viewers
  (ServerEntityHealthUpdate). Returns `{new_health, creatures}`; a dead or
  unknown creature is left alone (`nil`).
  """
  @spec heal(t(), non_neg_integer(), non_neg_integer()) :: {non_neg_integer() | nil, t()}
  def heal(%__MODULE__{} = cs, guid, amount) do
    case Map.get(cs.creatures, guid) do
      %{entity: %{health: health, max_health: max}, ai: %{state: state}} = creature
      when state != :dead and is_integer(health) and health > 0 and is_integer(max) ->
        new = min(health + max(amount, 0), max)

        if new != health, do: broadcast_to_viewers(guid, health_update(guid, new))
        {new, put(cs, put_in(creature.entity.health, new))}

      _ ->
        {nil, cs}
    end
  end

  @doc """
  Take `amount` health from a creature and tell its viewers
  (ServerEntityHealthUpdate, and ServerEntityDeathState when it dies). The
  attacker gains threat and the creature enters combat with it. A dead creature
  stops moving and respawns after its respawn time.

  Returns `{:ok, :damaged | :killed, info}` or `{:error, reason}`.
  """
  @spec damage(t(), non_neg_integer(), non_neg_integer(), non_neg_integer(), integer()) ::
          {{:ok, :damaged | :killed, map()} | {:error, term()}, t()}
  def damage(%__MODULE__{} = cs, guid, attacker_guid, amount, now) do
    case Map.get(cs.creatures, guid) do
      nil ->
        {{:error, :creature_not_found}, cs}

      %{ai: %{state: :dead}} ->
        {{:error, :creature_dead}, cs}

      # Evading (leashed, running home): immune, and damage doesn't pull it
      # back into combat (retail: "you can't keep them on you with damage";
      # docs/research/2026-10-11-combat-audit.md).
      %{ai: %{state: :evade}} ->
        {{:error, :evading}, cs}

      # A script made it invulnerable (a boss's shield phase).
      %{script_flags: %{invulnerable: true}} ->
        {{:error, :invulnerable}, cs}

      creature_state ->
        # Threat and combat for creatures that fight (not objects). A hit is an exchange
        # with the attacker, and with the owner of an attacking pet (the threat timeout,
        # CreatureCombat.touch/3).
        creature_state =
          cond do
            not fights?(creature_state) ->
              creature_state

            AI.in_combat?(creature_state.ai) ->
              %{creature_state | ai: AI.add_threat(creature_state.ai, attacker_guid, amount)}
              |> CreatureCombat.touch(attacker_guid, now)
              |> CreatureCombat.touch(pet_owner(cs, attacker_guid), now)

            true ->
              ai = AI.add_threat(creature_state.ai, attacker_guid, amount)

              enter_combat_state(%{creature_state | ai: ai}, attacker_guid, now)
              |> CreatureCombat.touch(pet_owner(cs, attacker_guid), now)
          end

        entity = creature_state.entity
        health = max((entity.health || 0) - amount, 0)
        creature_state = %{creature_state | entity: %{entity | health: health}}
        broadcast_to_viewers(guid, health_update(guid, health))

        info = %{
          remaining_health: health,
          max_health: entity.max_health,
          participants: AI.get_combat_participants(creature_state.ai)
        }

        if health == 0 do
          # Procs on its death (a player's debuff such as Analyze Weakness),
          # read before kill/2 clears its auras.
          {_auras, _events, procs} =
            BezgelorWorld.Spell.Procs.fire(
              Map.get(creature_state, :auras, %{}),
              :death,
              guid,
              attacker_guid,
              now
            )

          {{:ok, :killed, Map.put(info, :procs, procs)},
           put(cs, kill(creature_state, cs.world_id, now))}
        else
          {{:ok, :damaged, info}, put(cs, creature_state)}
        end
    end
  end

  # (Hits and kills go on the event stream from the zone, which knows the
  # attacker's character: Zone.EventHooks, combat.damage_dealt and combat.kill.)

  @doc "Put a creature in combat with `target_guid` (no-op if dead or unknown)."
  @spec enter_combat(t(), non_neg_integer(), non_neg_integer(), integer()) :: t()
  def enter_combat(%__MODULE__{} = cs, guid, target_guid, now) do
    case Map.get(cs.creatures, guid) do
      nil ->
        cs

      %{ai: %{state: :dead}} ->
        cs

      creature_state ->
        # (A scripted unit fights as its script says, whatever its model.)
        if fights?(creature_state) or
             (Map.has_key?(creature_state, :script_flags) and not plain_object?(creature_state)),
           do: put(cs, enter_combat_state(creature_state, target_guid, now)),
           else: cs
    end
  end

  # Does a hit put it in combat? Not an object spawned as a creature (CreatureCombat.combatant?/1)
  # and not a plain world object (mailbox, bind point, portal, harvest node), which has no AI
  # tick: one put in combat (a hit, a deflected hit) stayed in combat for good, and so did every
  # player on its threat list, with no out-of-combat regeneration.
  defp fights?(creature_state),
    do: CreatureCombat.combatant?(creature_state) and not plain_object?(creature_state)

  @doc """
  The respawn timer of a dead creature fired: back to life at its spawn point,
  for anyone who saw it die (NexusForever DeathState = null).
  """
  @spec respawn(t(), non_neg_integer()) :: t()
  def respawn(%__MODULE__{} = cs, guid) do
    case Map.get(cs.creatures, guid) do
      nil ->
        cs

      creature_state ->
        new_entity = %{
          creature_state.entity
          | health: creature_state.entity.max_health || creature_state.template.max_health,
            position: creature_state.spawn_position
        }

        broadcast_entity_commands(
          guid,
          CreatureMovement.stop_commands(new_entity.position) ++
            CreatureCombat.facing_commands(creature_state, false)
        )

        broadcast_to_viewers(guid, death_state(guid, false, new_entity.health))
        broadcast_to_viewers(guid, health_update(guid, new_entity.health))

        Logger.debug("Respawned creature #{new_entity.name} (#{guid})")

        put(
          cs,
          Map.merge(
            %{
              creature_state
              | entity: new_entity,
                ai: AI.respawn(creature_state.ai),
                respawn_timer: nil
            },
            %{
              move: nil,
              leash_position: nil,
              announced_target: nil,
              next_attack_at: nil,
              despawned: false,
              busy: false,
              busy_by: nil,
              incarnation: System.unique_integer([:positive, :monotonic]),
              casting_until: nil,
              fixate: nil,
              threat_sent: nil
            }
          )
        )
    end
  end

  @doc """
  A DespawnUnit effect (`Spell.UnitEffects`): a living creature leaves. Its viewers are sent
  ServerEntityDestroy and forget it, it drops out of every range query and it is dead to the AI
  and to targeting; it comes back as a new incarnation (`respawn/2`) when its spawn's respawn
  period has passed (`Zone.Respawn`, like a killed creature of its rank), and a spawn with no
  respawn (a script's) is removed for good. A dead, despawned or unknown creature is left alone.
  """
  @spec despawn_unit(t(), non_neg_integer()) :: t()
  def despawn_unit(%__MODULE__{} = cs, guid) do
    case Map.get(cs.creatures, guid) do
      %{} = creature_state ->
        if AI.dead?(creature_state.ai) or Map.get(creature_state, :despawned, false),
          do: cs,
          else: do_despawn_unit(cs, guid, creature_state)

      nil ->
        cs
    end
  end

  defp do_despawn_unit(cs, guid, creature_state) do
    spawn_def = Map.get(creature_state, :spawn_def) || %{}

    if spawn_def[:respawn_time_ms] == 0 do
      remove(cs, guid)
    else
      if creature_state.respawn_timer, do: Process.cancel_timer(creature_state.respawn_timer)

      respawn_ms =
        BezgelorCore.TimeScale.scale_ms(
          :respawn,
          BezgelorWorld.Zone.Respawn.delay(
            spawn_def[:respawn_time_ms] || creature_state.template.respawn_time,
            creature_difficulty(creature_state)
          )
        )

      timer =
        if is_integer(respawn_ms) and respawn_ms > 0,
          do: Process.send_after(self(), {:respawn_creature, guid}, respawn_ms)

      data = encode_packet(%BezgelorProtocol.Packets.World.ServerEntityDestroy{guid: guid})

      for pid <- CreatureViewers.viewers(guid) do
        BezgelorProtocol.Connection.send_packet(pid, :server_entity_destroy, data)
        send(pid, {:forget_creature, guid})
        CreatureViewers.remove(guid, pid)
      end

      put(
        cs,
        Map.merge(creature_state, %{
          ai: AI.set_dead(creature_state.ai),
          respawn_timer: timer,
          despawned: true,
          move: nil,
          busy: false
        })
      )
    end
  end

  @doc "A SetBusy effect: mark a creature busy with `by` (a player guid), or clear it."
  @spec set_busy(t(), non_neg_integer(), boolean(), non_neg_integer() | nil) :: t()
  def set_busy(%__MODULE__{} = cs, guid, busy?, by \\ nil),
    do: update(cs, guid, &Map.merge(&1, %{busy: busy?, busy_by: if(busy?, do: by)}))

  @doc """
  Is the creature busy (SetBusy) with someone other than `player`? The player who set it can
  press the unit again (their own use records decide what that counts); anyone else waits.
  """
  @spec busy?(t(), non_neg_integer(), non_neg_integer() | nil) :: boolean()
  def busy?(%__MODULE__{} = cs, guid, player \\ nil) do
    case Map.get(cs.creatures, guid) do
      %{busy: true} = c -> player == nil or Map.get(c, :busy_by) != player
      _ -> false
    end
  end

  @doc "Cancel every respawn timer (the zone is going away)."
  @spec cancel_timers(t()) :: :ok
  def cancel_timers(%__MODULE__{} = cs) do
    for {_guid, %{respawn_timer: timer}} <- cs.creatures, timer != nil do
      Process.cancel_timer(timer)
    end

    :ok
  end

  # A creature killed: dead AI (no more patrol or wandering), stopped where it
  # is (a flyer falls to the terrain below, Zone.CorpseFall),
  # ServerEntityDeathState to its viewers, respawn timer.
  defp kill(creature_state, world_id, now) do
    guid = creature_state.entity.guid
    died_at = CreatureCombat.current_position(creature_state, now)

    position =
      case CorpseFall.landing(world_id, creature_state.entity.creature_id, died_at) do
        {:fall, landing, fall_ms} ->
          fall_corpse(creature_state, world_id, died_at, landing, fall_ms)

        :stay ->
          # Stop it, and stop it turning to face its target (a corpse would keep
          # following the player round).
          if moving?(creature_state, now) or Map.get(creature_state, :announced_target) do
            broadcast_entity_commands(
              guid,
              CreatureMovement.stop_commands(died_at) ++
                [%{type: :set_rotation_defaults, blend: false}]
            )
          end

          died_at
      end

    creature_state =
      creature_state
      |> then(&%{&1 | entity: %{&1.entity | position: position}})
      |> Map.merge(%{move: nil, leash_position: nil, announced_target: nil, auras: %{}})
      |> Map.drop([:threat_seen, :threat_sent])

    broadcast_to_viewers(guid, death_state(guid, true, 0))

    # Its threat list is cleared, so it leaves combat (NexusForever OnDeath).
    if AI.in_combat?(creature_state.ai) do
      broadcast_to_viewers(guid, combat_state(guid, false))
      CreatureCombat.combat_stance(creature_state, false)
    end

    spawn_def = Map.get(creature_state, :spawn_def) || %{}
    # The importer's 300 s placeholder becomes a random time by rank (Zone.Respawn).
    respawn_ms =
      BezgelorCore.TimeScale.scale_ms(
        :respawn,
        BezgelorWorld.Zone.Respawn.delay(
          spawn_def[:respawn_time_ms] || creature_state.template.respawn_time,
          creature_difficulty(creature_state)
        )
      )

    timer =
      if is_integer(respawn_ms) and respawn_ms > 0,
        do: Process.send_after(self(), {:respawn_creature, guid}, respawn_ms)

    # The corpse goes well before the respawn, so nobody sees it stand up.
    Process.send_after(self(), {:despawn_corpse, guid}, corpse_ms(respawn_ms))

    %{creature_state | ai: AI.set_dead(creature_state.ai), respawn_timer: timer}
  end

  # A flyer's corpse comes down to the terrain (Zone.CorpseFall); returns where it lands.
  defp fall_corpse(%{entity: entity}, world_id, died_at, landing, fall_ms) do
    drop = elem(died_at, 1) - elem(landing, 1)

    broadcast_entity_commands(
      entity.guid,
      CorpseFall.commands(died_at, landing, fall_ms, entity.rotation || {0.0, 0.0, 0.0})
    )

    Logger.debug(
      "[CorpseFall] #{entity.name} (#{entity.guid}) falls #{Float.round(drop, 1)} m in #{fall_ms} ms to #{inspect(landing)}"
    )

    :telemetry.execute([:bezgelor, :corpse_fall, :fall], %{drop: drop, ms: fall_ms}, %{
      creature_id: entity.creature_id,
      world_id: world_id
    })

    landing
  end

  defp creature_difficulty(%{entity: %{creature_id: id}}) when is_integer(id) do
    case BezgelorData.Store.get(:creatures, id) do
      {:ok, creature} -> Map.get(creature, :difficulty_id)
      :error -> nil
    end
  end

  defp creature_difficulty(_creature_state), do: nil

  # -- auras (lasting effects) ---------------------------------------------------

  @doc """
  A lasting effect lands on a creature (see `BezgelorWorld.Spell.Caster`
  `{:apply_aura, ...}`), by the stacking rules of `BezgelorWorld.Spell.Auras`;
  its viewers are told (`BezgelorWorld.Spell.AuraPackets`: crowd control,
  replaced applications, stack counts), and crowd control stops a moving
  creature.
  """
  @spec apply_aura(t(), non_neg_integer(), map(), integer()) :: t()
  def apply_aura(%__MODULE__{} = cs, guid, aura, now) do
    case Map.get(cs.creatures, guid) do
      %{ai: %{state: state}} = c when state not in [:dead, :evade] ->
        apply_diminished(cs, c, guid, aura, now)

      _ ->
        cs
    end
  end

  # Taunt and Pacify diminish (Spell.DiminishingReturns).
  defp apply_diminished(cs, c, guid, aura, now) do
    case BezgelorWorld.Spell.DiminishingReturns.apply(Map.get(c, :cc_dr, %{}), aura[:cc_state], now) do
      {:immune, dr} ->
        refuse_cc(guid, aura, AuraPackets.cc_result(:diminishing_returns_trigger_cap))
        put(cs, Map.put(c, :cc_dr, dr))

      {:ok, factor, dr} ->
        aura = if factor < 1.0, do: Map.update(aura, :duration, 0, &trunc(&1 * factor)), else: aura
        add_aura(cs, Map.put(c, :cc_dr, dr), guid, aura, now)
    end
  end

  # Its viewers' combat log says why it did not land.
  defp refuse_cc(guid, %{cc_state: cc} = aura, result) when is_integer(cc),
    do: broadcast_to_viewers(guid, AuraPackets.cc_log(guid, Map.get(aura, :caster_guid) || 0, Map.get(aura, :spell4_id) || 0, cc, result: result))

  defp refuse_cc(_guid, _aura, _result), do: :ok

  defp add_aura(cs, c, guid, aura, now) do
    {auras, events} = Auras.add(Map.get(c, :auras, %{}), aura, now)
    announce(guid, events, auras)

    c =
      if Enum.any?(events, &match?({:added, %{cc_state: cc}} when is_integer(cc), &1)),
        do: CreatureCombat.held(c, now),
        else: c

    %{put(cs, Map.put(c, :auras, auras)) | aura_holders: MapSet.put(cs.aura_holders, guid)}
  end

  @doc """
  Remove a creature's auras that `selector` picks (`Spell.Auras.selector/1`:
  SpellForceRemove, dispel, CCStateBreak), telling its viewers.
  """
  @spec remove_auras(t(), non_neg_integer(), term(), atom(), keyword()) :: t()
  def remove_auras(%__MODULE__{} = cs, guid, selector, reason, opts \\ []) do
    case Map.get(cs.creatures, guid) do
      %{auras: auras} = c when map_size(auras) > 0 ->
        {auras, events} = Auras.remove(auras, selector, reason, opts)
        announce(guid, events, auras)
        put(cs, Map.put(c, :auras, auras)) |> recharge_armor_after_cc(guid, events)

      _ ->
        cs
    end
  end

  @doc "A creature's auras (a `Spell.Auras` container)."
  @spec auras(t(), non_neg_integer()) :: map()
  def auras(%__MODULE__{} = cs, guid),
    do: cs.creatures |> Map.get(guid, %{}) |> Map.get(:auras, %{})

  @doc """
  Periodic auras due a tick: returns them as `{creature_guid, aura}` (for the
  zone to run through `Caster.periodic_tick/3`) with their next tick
  scheduled. O(creatures holding auras).
  """
  @spec due_ticks(t(), integer()) :: {t(), [{non_neg_integer(), map()}]}
  def due_ticks(%__MODULE__{aura_holders: holders} = cs, now) do
    Enum.reduce(holders, {cs, []}, fn guid, {cs, due} ->
      case Map.get(cs.creatures, guid) do
        %{auras: auras} = c when map_size(auras) > 0 ->
          {auras, ticks} = Auras.advance_ticks(auras, now)
          {put(cs, %{c | auras: auras}), due ++ Enum.map(ticks, &{guid, &1})}

        _ ->
          {cs, due}
      end
    end)
  end

  @doc "Drop expired auras, telling viewers (CC removed, buff removed)."
  @spec expire_auras(t(), integer()) :: t()
  def expire_auras(%__MODULE__{aura_holders: holders} = cs, now) do
    Enum.reduce(holders, cs, fn guid, cs ->
      case Map.get(cs.creatures, guid) do
        nil ->
          %{cs | aura_holders: MapSet.delete(cs.aura_holders, guid)}

        c ->
          {auras, events} = Auras.expire(Map.get(c, :auras, %{}), now)

          cs =
            if events == [] do
              cs
            else
              announce(guid, events, auras)
              cs |> put(Map.put(c, :auras, auras)) |> recharge_armor_after_cc(guid, events)
            end

          if auras == %{},
            do: %{cs | aura_holders: MapSet.delete(cs.aura_holders, guid)},
            else: cs
      end
    end)
  end

  defp announce(guid, events, auras) do
    log_aura_events(guid, events)

    guid
    |> AuraPackets.for_events(events, auras)
    |> Enum.each(&broadcast_to_viewers(guid, &1))
  end

  # A creature gaining or losing an immunity (SpellEffectImmunity: an NPE Sim-Turret's Turret
  # Immune) or a crowd-control state (a stun, a Moment of Opportunity's Vulnerability and
  # Disable), at debug, so a report of a creature that can't be hurt or keeps acting shows why.
  defp log_aura_events(guid, events) do
    Enum.each(events, fn
      {:added, aura} ->
        if logged_aura?(aura),
          do: Logger.debug("[Auras] creature #{guid} gains #{describe_aura(aura)}")

      {:removed, aura, reason} ->
        if logged_aura?(aura),
          do: Logger.debug("[Auras] creature #{guid} loses #{describe_aura(aura)} (#{reason})")

      _ ->
        :ok
    end)
  end

  defp logged_aura?(aura), do: is_integer(aura[:effect_immunity]) or is_integer(aura[:cc_state])

  defp describe_aura(aura) do
    what =
      cond do
        is_integer(aura[:effect_immunity]) -> "immunity to effect type #{aura.effect_immunity}"
        true -> "CC state #{aura.cc_state}"
      end

    "spell4 #{aura[:spell4_id]} (#{what}, cast #{aura[:cast_id]} by #{aura[:caster_guid]})"
  end

  # -- interrupt armor (Spell.InterruptArmor) --------------------------------------

  @stat_interrupt_armor 21

  @doc """
  A creature's interrupt armor: `{current, max}`. The base is its spawn's
  stat 21 (NexusForever entity_stats InterruptArmour, also sent in its
  ServerEntityCreate); its ModifyInterruptArmor auras add to the current.
  """
  @spec interrupt_armor(t(), non_neg_integer()) :: {non_neg_integer(), non_neg_integer()}
  def interrupt_armor(%__MODULE__{} = cs, guid) do
    case Map.get(cs.creatures, guid) do
      nil -> {0, 0}
      c -> {base_armor(c) + Auras.interrupt_armor(Map.get(c, :auras, %{})), max_armor(c)}
    end
  end

  @doc """
  An interrupting CC hit a creature: a point of armor goes (`:blocked`; its
  viewers get Stat 21) or it had none (`:applies`).
  """
  @spec interrupt_armor_hit(t(), non_neg_integer()) :: {:blocked | :applies, t()}
  def interrupt_armor_hit(%__MODULE__{} = cs, guid) do
    case Map.get(cs.creatures, guid) do
      nil ->
        {:applies, cs}

      c ->
        case InterruptArmor.hit(base_armor(c), Map.get(c, :auras, %{})) do
          {:blocked, base, auras} ->
            c =
              c
              |> Map.put(:interrupt_armor, base)
              |> Map.put(:auras, auras)
              |> Map.put(:armor_hit_at, System.monotonic_time(:millisecond))

            broadcast_to_viewers(guid, armor_stat(guid, base + Auras.interrupt_armor(auras)))
            {:blocked, put(cs, c)}

          {:applies, _base, _auras} ->
            {:applies, cs}
        end
    end
  end

  # Interrupt armor taken by CC that didn't get through comes back
  # InterruptArmor_RechargeCount (46) points every InterruptArmor_RechargeTime
  # (45) ms after the last point went: the client's unit properties
  # (UnitProperty2 1000 ms / 1; CreatureLevel x Creature2Difficulty, Primes
  # slower). Retail players: "IA regenerates very quickly; dump your CC all at
  # once" (docs/research/2026-10-11-combat-audit.md).
  @recharge_time 45
  @recharge_count 46

  @doc false
  def recharge_armor(%{armor_hit_at: hit_at} = c, now) when is_integer(hit_at) do
    max = max_armor(c)
    base = base_armor(c)
    {interval, count} = armor_recharge(c)

    cond do
      base >= max ->
        Map.put(c, :armor_hit_at, nil)

      now - hit_at >= interval ->
        base = min(base + count, max)

        broadcast_to_viewers(
          c.entity.guid,
          armor_stat(c.entity.guid, base + Auras.interrupt_armor(Map.get(c, :auras, %{})))
        )

        c |> Map.put(:interrupt_armor, base) |> Map.put(:armor_hit_at, if(base < max, do: now))

      true ->
        c
    end
  end

  def recharge_armor(c, _now), do: c

  # Creature2OverrideProperties (not extracted) sets RechargeTime per creature,
  # most often 5000 ms; CreatureLevel leaves it 0. Without a value of its own a
  # creature recharges a point every 5 s.
  @default_recharge_ms 5_000

  defp armor_recharge(%{entity: %{creature_id: id, level: level}}) when is_integer(id) do
    interval = BezgelorWorld.CreatureProperties.property(id, level || 1, @recharge_time)
    count = BezgelorWorld.CreatureProperties.property(id, level || 1, @recharge_count)
    {if(interval > 0, do: trunc(interval), else: @default_recharge_ms), max(trunc(count), 1)}
  end

  defp armor_recharge(_c), do: {@default_recharge_ms, 1}

  # Base armor comes back to full when the last crowd control on the creature
  # ends (designed; see Spell.InterruptArmor).
  defp recharge_armor_after_cc(cs, guid, events) do
    cc_ended? = Enum.any?(events, &match?({:removed, %{cc_state: cc}, _} when is_integer(cc), &1))

    with true <- cc_ended?,
         %{} = c <- Map.get(cs.creatures, guid),
         [] <- Auras.cc_states(Map.get(c, :auras, %{})),
         max when max > 0 <- max_armor(c),
         base when base < max <- base_armor(c) do
      broadcast_to_viewers(guid, armor_stat(guid, max + Auras.interrupt_armor(c.auras)))
      put(cs, Map.put(c, :interrupt_armor, max))
    else
      _ -> cs
    end
  end

  defp base_armor(c), do: Map.get(c, :interrupt_armor) || max_armor(c)

  defp max_armor(c) do
    (Map.get(c, :spawn_def) || %{})
    |> Map.get(:stat_overrides, [])
    |> Kernel.||([])
    |> Enum.find_value(0, fn
      # -1: infinite (a boss outside its interrupt windows).
      %{stat_id: @stat_interrupt_armor, value: v} when is_number(v) and v != 0 -> trunc(v)
      _ -> nil
    end)
  end

  defp armor_stat(guid, value),
    do:
      {:server_entity_stat_update_integer,
       encode_packet(%BezgelorProtocol.Packets.World.ServerEntityStatUpdateInteger{
         unit_id: guid,
         stat: @stat_interrupt_armor,
         value: value
       })}

  @doc """
  Fire a creature's procs for `trigger` (`Spell.Procs`; e.g. a player's
  debuff on it that procs when it dies): `{cs, casts}`.
  """
  @spec fire_procs(t(), non_neg_integer(), atom(), non_neg_integer() | nil, integer()) ::
          {t(), [{non_neg_integer(), map()}]}
  def fire_procs(%__MODULE__{} = cs, guid, trigger, other, now) do
    case Map.get(cs.creatures, guid) do
      %{auras: auras} = c when map_size(auras) > 0 ->
        {auras, events, casts} = BezgelorWorld.Spell.Procs.fire(auras, trigger, guid, other, now)
        announce(guid, events, auras)
        {put(cs, Map.put(c, :auras, auras)), casts}

      _ ->
        {cs, []}
    end
  end

  # How long a corpse stays: 30 s, or half the respawn time if that's shorter.
  @corpse_ms 30_000
  # The corpse's time follows the respawn's: the scaled one (BezgelorCore.TimeScale), so it
  # still goes well before the respawn.
  defp corpse_ms(respawn_ms) when is_integer(respawn_ms) and respawn_ms > 0,
    do: min(corpse_budget(), div(respawn_ms, 2))

  defp corpse_ms(_respawn_ms), do: corpse_budget()

  defp corpse_budget, do: BezgelorCore.TimeScale.scale_ms(:respawn, @corpse_ms)

  @doc """
  A corpse's time is up: it leaves its viewers' clients (ServerEntityDestroy)
  and their views, and range queries for views stop returning it until it
  respawns.
  """
  @spec despawn_corpse(t(), non_neg_integer()) :: t()
  def despawn_corpse(%__MODULE__{} = cs, guid) do
    case Map.get(cs.creatures, guid) do
      %{ai: %{state: :dead}} = creature_state ->
        {:ok, writer} =
          BezgelorProtocol.Packets.World.ServerEntityDestroy.write(
            %BezgelorProtocol.Packets.World.ServerEntityDestroy{guid: guid},
            BezgelorProtocol.PacketWriter.new()
          )

        data = BezgelorProtocol.PacketWriter.to_binary(writer)

        for pid <- CreatureViewers.viewers(guid) do
          BezgelorProtocol.Connection.send_packet(pid, :server_entity_destroy, data)
          send(pid, {:forget_creature, guid})
          CreatureViewers.remove(guid, pid)
        end

        # A script's spawn (no respawn) is gone for good once its corpse is.
        if get_in(creature_state, [:spawn_def, :respawn_time_ms]) == 0,
          do: %{
            cs
            | creatures: Map.delete(cs.creatures, guid),
              aura_holders: MapSet.delete(cs.aura_holders, guid)
          },
          else: put(cs, Map.put(creature_state, :despawned, true))

      _ ->
        cs
    end
  end

  @entity_type_pet 24

  @doc """
  Spawn a class pet (`BezgelorWorld.Zone.Pets`): Creature2 `creature_id` at
  `position`, entity type Pet (24, NexusForever PetEntityModel with its
  owner), on its owner's faction, never wandering or aggroing on its own.
  `pet` (`%{owner, spell4_id, expires_at}`) is kept in its spawn definition.
  """
  @spec spawn_pet(t(), non_neg_integer(), tuple(), non_neg_integer(), non_neg_integer(), map()) ::
          {{:ok, non_neg_integer()} | {:error, term()}, t()}
  def spawn_pet(%__MODULE__{} = cs, creature_id, {x, y, z}, level, faction, pet) do
    spawn_def = %{
      creature_id: creature_id,
      position: [x, y, z],
      entity_type: @entity_type_pet,
      faction1: faction,
      faction2: faction,
      pet: pet,
      stat_overrides: [%{stat_id: 10, value: level / 1}],
      respawn_time_ms: 0
    }

    case spawn_creature_from_def(spawn_def, cs.world_id) do
      {:ok, creature_state} -> {{:ok, creature_state.entity.guid}, put(cs, creature_state)}
      {:error, reason} -> {{:error, reason}, cs}
    end
  end

  @doc """
  A knockback or pull (ForcedMove) moves a living creature to `position`: it
  stops any movement and its viewers see it placed there (ServerEntityCommand
  SetPosition, blended).
  """
  @spec forced_move(t(), non_neg_integer(), tuple(), integer()) :: t()
  def forced_move(%__MODULE__{} = cs, guid, position, now) do
    case Map.get(cs.creatures, guid) do
      %{ai: %{state: state}} = c when state != :dead ->
        c = CreatureCombat.held(c, now)
        broadcast_entity_commands(guid, CreatureMovement.stop_commands(position))
        put(cs, %{c | entity: %{c.entity | position: position}})

      _ ->
        cs
    end
  end

  @doc "A pet creature's owner, or nil."
  @spec pet_owner(t(), non_neg_integer()) :: non_neg_integer() | nil
  def pet_owner(%__MODULE__{} = cs, guid),
    do: get_in(cs.creatures, [guid, :spawn_def, :pet, :owner])

  # Entering combat while patrolling or wandering: the client would keep the
  # creature walking, so stop it where the server thinks it is. The AI
  # remembers a spline patrol's spot and resumes from there once idle again.
  defp enter_combat_state(creature_state, target_guid, now) do
    position = CreatureCombat.current_position(creature_state, now)

    if moving?(creature_state, now),
      do:
        broadcast_entity_commands(
          creature_state.entity.guid,
          CreatureMovement.stop_commands(position)
        )

    %{
      creature_state
      | ai: AI.enter_combat(creature_state.ai, target_guid),
        entity: %{creature_state.entity | position: position}
    }
    |> CreatureCombat.touch(target_guid, now)
    |> CreatureCombat.entered_combat(position)
  end

  defp moving?(creature_state, now),
    do:
      Map.get(creature_state, :move) != nil or AI.current_position(creature_state.ai, now) != nil

  # -- AI ---------------------------------------------------------------------------

  @doc """
  One AI tick. Creatures in combat or evading are processed every tick
  (`BezgelorWorld.Zone.CreatureCombat`); with `idle: true` the others too
  (patrols, wandering, and aggro on nearby players). `players` is the zone's
  players as CreatureCombat sees them. Returns the creatures' casts for the
  zone to run, as `{creature_guid, request}`.
  """
  @spec tick(t(), map(), integer(), keyword()) :: {t(), [{non_neg_integer(), map()}]}
  def tick(%__MODULE__{} = cs, players, now, opts \\ []) do
    idle? = Keyword.get(opts, :idle, true)
    players? = map_size(players) > 0

    range = Keyword.get(opts, :activity_range, CreatureActivity.default_range())
    cells = if players?, do: CreatureActivity.awake_cells(players, range), else: MapSet.new()

    Enum.reduce(cs.creatures, {cs, []}, fn {_guid, creature_state}, {cs, casts} ->
      cond do
        # Plain world objects (mailboxes, bind points, harvest nodes, portals)
        # have no AI: nothing to tick, no aggro scan.
        plain_object?(creature_state) ->
          {cs, casts}

        active?(creature_state.ai) ->
          before = creature_state.ai.state
          creature_state = recharge_armor(creature_state, now)
          {creature_state, new_casts} = CreatureCombat.tick(creature_state, players, now)
          cs = put(cs, creature_state)

          cs =
            if before == :combat and creature_state.ai.state == :evade,
              do: evaded(cs, creature_state),
              else: cs

          {cs, new_casts ++ casts}

        not players? ->
          {cs, casts}

        # Creatures far from every player sleep (Zone.CreatureActivity, #93).
        idle? ->
          if CreatureActivity.awake?(cells, creature_state.entity.position, range),
            do: {idle_tick(cs, creature_state, players, now), casts},
            else: {cs, casts}

        # Between idle ticks, creatures already patrolling or wandering still
        # get their next leg as soon as one ends (aggro scans stay on idle
        # ticks); waiting up to a second made them stop and start.
        creature_state.ai.state in [:patrol, :wandering] and
            CreatureActivity.awake?(cells, creature_state.entity.position, range) ->
          {move_tick(cs, creature_state, now), casts}

        true ->
          {cs, casts}
      end
    end)
  end

  defp active?(ai), do: ai.state in [:combat, :evade]

  defp plain_object?(%{spawn_def: %{plain: true}}), do: true

  defp plain_object?(%{spawn_def: %{entity_type: type}}) when type in @plain_object_types,
    do: true

  defp plain_object?(_), do: false

  # A creature that just started to evade resets: its auras go (debuffs, crowd
  # control and DoTs from the fight, told to its viewers) and its base
  # interrupt armor comes back, as it heals to full when it gets home
  # (CreatureCombat). Designed: retail evade is a full reset (health,
  # cooldowns; docs/research/2026-10-11-combat-audit.md).
  defp evaded(cs, %{entity: %{guid: guid}} = c) do
    cs =
      case Map.get(c, :auras, %{}) do
        auras when map_size(auras) > 0 ->
          {auras, events} = Auras.remove(auras, :all, :removed)
          announce(guid, events, auras)
          put(cs, Map.put(c, :auras, auras))

        _ ->
          cs
      end

    restore_armor(cs, guid)
  end

  # Base interrupt armor back to full (evade), told to its viewers if it changed.
  defp restore_armor(cs, guid) do
    case Map.get(cs.creatures, guid) do
      %{} = c ->
        max = max_armor(c)

        if base_armor(c) < max do
          broadcast_to_viewers(
            guid,
            armor_stat(guid, max + Auras.interrupt_armor(Map.get(c, :auras, %{})))
          )
        end

        put(cs, c |> Map.put(:interrupt_armor, nil) |> Map.put(:armor_hit_at, nil))

      nil ->
        cs
    end
  end

  # An idle creature (standing, patrolling or wandering): aggro on a hostile
  # player in range, else carry on.
  defp idle_tick(cs, %{ai: ai} = creature_state, players, now) do
    target =
      if ai.state in [:idle, :patrol, :wandering],
        do:
          CreatureCombat.aggro_target(
            creature_state,
            players,
            CreatureCombat.current_position(creature_state, now)
          )

    cond do
      target != nil ->
        put(cs, enter_combat_state(creature_state, target, now))

      needs_ai_processing?(creature_state, now) ->
        case process_creature_ai(creature_state, now) do
          {:no_change, _} -> cs
          {:updated, new_creature_state} -> put(cs, new_creature_state)
        end

      true ->
        cs
    end
  end

  defp move_tick(cs, creature_state, now) do
    case process_creature_ai(creature_state, now) do
      {:no_change, _} -> cs
      {:updated, new_creature_state} -> put(cs, new_creature_state)
    end
  end

  # Idle creatures that move (or may start to)
  defp needs_ai_processing?(%{ai: ai}, now) do
    ai.state == :wandering or
      ai.state == :patrol or
      (ai.state == :idle and ai.patrol_enabled) or
      (ai.state == :idle and AI.can_wander?(ai, now))
  end

  # Patrols and wandering (combat and evade are CreatureCombat's).
  defp process_creature_ai(%{ai: ai, template: template, entity: entity} = creature_state, now) do
    context = %{attack_speed: template.attack_speed, position: entity.position}

    case AI.tick(ai, context) do
      :none ->
        {:no_change, creature_state}

      {:start_wander, new_ai} ->
        broadcast_entity_commands(
          entity.guid,
          CreatureMovement.path_commands(new_ai.movement_path, new_ai.wander_speed)
        )

        # The client animates the path; the entity's position is where it ends.
        {:updated, %{creature_state | ai: new_ai, entity: path_end(entity, new_ai.movement_path)}}

      {:wander_complete, new_ai} ->
        {:updated, %{creature_state | ai: new_ai}}

      {:start_patrol, new_ai} ->
        broadcast_entity_commands(
          entity.guid,
          CreatureMovement.path_commands(new_ai.movement_path, new_ai.patrol_speed)
        )

        {:updated, %{creature_state | ai: new_ai, entity: path_end(entity, new_ai.movement_path)}}

      {:patrol_segment_complete, new_ai} ->
        {:updated, %{creature_state | ai: new_ai}}

      {:start_spline_patrol, new_ai, position} ->
        # One command; the client follows the whole spline from here on.
        {_elapsed, t} = AI.spline_progress(new_ai, now)

        broadcast_entity_commands(
          entity.guid,
          CreatureMovement.spline_commands(new_ai.patrol_spline, t)
        )

        {:updated, %{creature_state | ai: new_ai, entity: %{entity | position: position}}}

      {:spline_patrol_moved, new_ai, position} ->
        {:updated, %{creature_state | ai: new_ai, entity: %{entity | position: position}}}

      {:spline_patrol_complete, new_ai, position} ->
        {:updated, %{creature_state | ai: new_ai, entity: %{entity | position: position}}}
    end
  end

  # Where a creature ends a wander or patrol path, facing as its clients draw it there (along its
  # last leg, `CreatureMovement.path_end_rotation/3`): the facing positional prerequisites read
  # (Impale's and Stagger's behind cone, `Spell.Prerequisite` type 108). With the spawn facing kept,
  # a creature that had walked off was "behind" where its back was not.
  defp path_end(entity, path) do
    %{
      entity
      | position: List.last(path) || entity.position,
        rotation: CreatureMovement.path_end_rotation(path, entity.position, entity.rotation)
    }
  end

  # -- spawning from static data ----------------------------------------------------

  defp spawn_from_definitions(cs, spawn_defs) do
    spawn_defs
    # Units of an event the server doesn't run (Zone.SceneProps.unrun_event?/1) aren't spawned.
    |> Enum.reject(&BezgelorWorld.Zone.SceneProps.unrun_event?(Map.get(&1, :creature_id)))
    |> Enum.reduce({0, cs}, fn spawn_def, {count, cs} ->
      case spawn_creature_from_def(spawn_def, cs.world_id) do
        {:ok, creature_state} ->
          {count + 1, put(cs, creature_state)}

        {:error, reason} ->
          Logger.warning(
            "Failed to spawn creature #{spawn_def.creature_id} at #{inspect(spawn_def.position)}: #{inspect(reason)}"
          )

          {count, cs}
      end
    end)
  end

  defp spawn_creature_from_def(spawn_def, world_id) do
    creature_id = spawn_def.creature_id
    # A vehicle (the Exile Stinger) is created as one, so the client offers to board it.
    spawn_def = BezgelorWorld.Zone.VehicleSeats.mark(spawn_def, creature_id)
    [x, y, z] = spawn_def.position
    position = {x, y, z}

    case get_creature_template(creature_id, spawn_def) do
      {:error, reason} ->
        {:error, reason}

      {:ok, template, display_info, outfit_info} ->
        # A unit whose guid its spawner already named (a ground cast's field unit, Spell.FieldUnit).
        guid = spawn_def[:guid] || WorldManager.generate_guid(:creature)

        # The level the client is told (the spawn's captured Level stat, else
        # the template's) and the max health it derives from it.
        level = spawn_level(spawn_def, template.level)
        max_health = BezgelorWorld.CreatureProperties.max_health(creature_id, level)
        max_health = if max_health > 0, do: max_health, else: template.max_health

        entity = %Entity{
          guid: guid,
          type: :creature,
          name: template.name,
          display_info: display_info,
          outfit_info: outfit_info,
          faction:
            spawn_def[:faction1] || creature2_faction(creature_id) ||
              faction_to_int(template.faction),
          level: level,
          position: position,
          rotation: spawn_rotation(spawn_def[:rotation]),
          creature_id: creature_id,
          health: max_health,
          max_health: max_health
        }

        ai_opts =
          if static_entity?(spawn_def),
            do: [wander_enabled: false],
            else: build_ai_options(spawn_def, world_id, position)

        # Movement starts on the AI tick once the zone has players, which keeps
        # server and client timing in sync.
        {:ok,
         %{
           entity: entity,
           template: template,
           ai: AI.new(position, ai_opts),
           spawn_position: position,
           incarnation: System.unique_integer([:positive, :monotonic]),
           respawn_timer: nil,
           spawn_def:
             spawn_def
             |> Map.put(:vendor, vendor?(creature_id))
             |> BezgelorWorld.Zone.SceneProps.mark(creature_id),
           world_id: world_id
         }}
    end
  end

  # The facing a spawn was captured with (NexusForever creature.Rotation: yaw,
  # pitch, roll in radians; yaw first), as the entity's rotation. It is what
  # ServerEntityCreate's SetRotation sends and what a creature returns to when
  # it leaves a fight (`CreatureCombat`). Spawn definitions carry a list (the
  # static data) or a tuple (scripts); none means north (0, 0, 0).
  defp spawn_rotation([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
    do: {x / 1, y / 1, z / 1}

  defp spawn_rotation({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {x / 1, y / 1, z / 1}

  defp spawn_rotation(_), do: {0.0, 0.0, 0.0}

  # NexusForever entity_stats Level (stat 10), as sent in ServerEntityCreate.
  defp spawn_level(spawn_def, default) do
    Enum.find_value(spawn_def[:stat_overrides] || [], default, fn
      %{stat_id: 10, value: level} when level > 0 -> trunc(level)
      _ -> nil
    end)
  end

  # World objects spawned through the creature pipeline (NexusForever entity types
  # Simple 10, AiTurret 13, SimpleCollidable 32: arrows, pads, barriers, holograms)
  # never wander or auto-patrol; only NonPlayer (0) units move.
  defp static_entity?(spawn_def), do: (spawn_def[:entity_type] || 0) != 0

  # Vendors are created with HasInteractionPrereq, which is what makes the client
  # show them as vendors (and give them a nameplate). Not a banker, auctioneer or
  # other service NPC with nothing to sell (`BezgelorWorld.Vendor.offered?/1`).
  defp vendor?(creature_id), do: BezgelorWorld.Vendor.offered?(creature_id)

  # AI options from the spawn definition:
  #   - patrol_waypoints: [...] - pre-enriched patrol waypoints from entity_spline matching
  #   - patrol_path: "path_name" - named patrol path from patrol_paths.json
  #   - patrol_path_id: 123 - NexusForever entity_spline (Spline2 id + mode + speed)
  #   - spline_id: 123 - numeric spline ID from client Spline2.tbl data
  #   - auto_spline: true - opt-in: guess the nearest spline within 15 units
  #   - wander: true - opt-in random wandering
  # With none of these the creature stands still, like NexusForever spawns
  # without an entity_spline.
  defp build_ai_options(spawn_def, world_id, position) do
    patrol_opts(spawn_def, world_id, position) ++
      [wander_enabled: Map.get(spawn_def, :wander, false)]
  end

  defp patrol_opts(spawn_def, world_id, position) do
    waypoints = Map.get(spawn_def, :patrol_waypoints)

    cond do
      is_list(waypoints) and length(waypoints) > 1 ->
        [
          patrol_waypoints: waypoints,
          patrol_speed: Map.get(spawn_def, :patrol_speed, 3.0),
          patrol_mode: Map.get(spawn_def, :patrol_mode, :cyclic)
        ]

      # NexusForever entity_spline: the client follows the Spline2 table spline
      # itself (SetPositionSpline with the spline id, mode and speed).
      spline_id = Map.get(spawn_def, :patrol_path_id) ->
        table_spline_opts(spawn_def, spline_id, position)

      spline_id = Map.get(spawn_def, :spline_id) ->
        case Store.get_spline_as_patrol(spline_id) do
          {:ok, patrol_data} ->
            [
              patrol_waypoints: patrol_data.waypoints,
              patrol_speed: Map.get(spawn_def, :spline_speed, patrol_data.speed),
              patrol_mode: Map.get(spawn_def, :spline_mode, patrol_data.mode)
            ]

          :error ->
            Logger.warning("Spline #{spline_id} not found for creature spawn")
            []
        end

      path_name = Map.get(spawn_def, :patrol_path) ->
        case Store.get_patrol_path(path_name) do
          {:ok, patrol_data} ->
            [
              patrol_waypoints: patrol_data.waypoints,
              patrol_speed: patrol_data.speed,
              patrol_mode: patrol_data.mode
            ]

          :error ->
            Logger.warning("Patrol path '#{path_name}' not found for creature spawn")
            []
        end

      Map.get(spawn_def, :auto_spline, false) ->
        find_auto_spline(world_id, position)

      true ->
        []
    end
  end

  # entity_spline Mode is the client's spline mode (0-10, all implemented by the
  # client; 8, the most common, is an out-and-back patrol pausing once at each
  # end). Speed -1 means the client times the spline from the nodes' frameTime.
  # The creature starts at the point of its first pass nearest its spawn
  # position (NexusForever captured spawns part-way along their patrols).
  defp table_spline_opts(spawn_def, spline_id, position) do
    mode = Map.get(spawn_def, :patrol_mode) || 0
    speed = Map.get(spawn_def, :patrol_speed) || -1.0

    with {:ok, spline} <- Store.get_spline(spline_id),
         nodes =
           Enum.map(spline.nodes, fn node ->
             %{
               position: {node.position0, node.position1, node.position2},
               delay: node.delay || 0.0,
               frame_time: node.frame_time || 0.0
             }
           end),
         {:ok, patrol_spline} <-
           Spline.new(spline_id, nodes, spline.spline_type || 1, mode, speed) do
      [
        patrol_spline: patrol_spline,
        patrol_spline_elapsed: Spline.elapsed_nearest(patrol_spline, position)
      ]
    else
      :error ->
        Logger.warning("Spline #{spline_id} not found for creature spawn")
        []

      {:error, reason} ->
        Logger.warning("Spline #{spline_id} unusable for creature spawn: #{inspect(reason)}")
        []
    end
  end

  # Opt-in: the nearest spline to the spawn position (15 units balances coverage
  # with accuracy). The spatial index is built once, on first use.
  defp find_auto_spline(world_id, position) do
    case Store.find_nearest_spline_indexed(spline_index(), world_id, position, max_distance: 15.0) do
      {:ok, spline_id, _distance} ->
        case Store.get_spline_as_patrol(spline_id) do
          {:ok, patrol_data} ->
            [
              patrol_waypoints: patrol_data.waypoints,
              patrol_speed: patrol_data.speed,
              patrol_mode: patrol_data.mode
            ]

          :error ->
            Logger.warning("Spline #{spline_id} found but get_spline_as_patrol failed")
            []
        end

      :none ->
        []
    end
  end

  defp spline_index do
    case :persistent_term.get({__MODULE__, :spline_index}, nil) do
      nil ->
        index = Store.build_spline_spatial_index()
        :persistent_term.put({__MODULE__, :spline_index}, index)
        index

      index ->
        index
    end
  end

  # Creature template: a hardcoded test template, else built from BezgelorData.
  # Returns {:ok, template, display_info, outfit_info} or {:error, reason}.
  defp get_creature_template(creature_id, spawn_def) do
    case CreatureTemplate.get(creature_id) do
      nil ->
        case BezgelorData.get_creature(creature_id) do
          {:ok, creature_data} -> build_template_from_data(creature_id, creature_data, spawn_def)
          :error -> {:error, :template_not_found}
        end

      template ->
        display_info =
          if spawn_def[:display_info] && spawn_def.display_info > 0,
            do: spawn_def.display_info,
            else: template.display_info

        {:ok, template, display_info, spawn_def[:outfit_info] || 0}
    end
  end

  # A CreatureTemplate-compatible struct from BezgelorData. Its health and
  # damage are placeholders: the spawn's level and CreatureLevel-based
  # properties are what the client sees and spells use. Its level is what a
  # spawn without a captured Level stat gets: the Creature2 row's
  # minLevel..maxLevel (`CreatureProperties.level/1`), the tier's band only for
  # a row that names none. The band alone made a level 5 holdout's attackers
  # level 9 and 10 (bez-450).
  defp build_template_from_data(creature_id, creature_data, spawn_def) do
    tier_id = Map.get(creature_data, :tier_id, 1)
    difficulty_id = Map.get(creature_data, :difficulty_id, 1)
    level = BezgelorWorld.CreatureProperties.level(creature_id) || tier_to_level(tier_id)
    {damage_min, damage_max} = calculate_damage(level, difficulty_id)
    ai_type = archetype_to_ai_type(Map.get(creature_data, :archetype_id, 0))

    template = %CreatureTemplate{
      id: creature_id,
      name: get_creature_name(creature_data),
      level: level,
      max_health: calculate_max_health(tier_id, difficulty_id, level),
      faction: :hostile,
      # Creature2 names a display *group*; the entity packet carries one of its
      # Creature2DisplayInfo ids (by weight). Sending the group id drew script
      # spawns as the client's placeholder symbol (2026-10-12).
      display_info:
        BezgelorData.Store.display_info_for_group(
          Map.get(creature_data, :display_group_id, 0),
          :rand.uniform()
        ),
      ai_type: ai_type,
      aggro_range: if(ai_type == :aggressive, do: 15.0, else: 0.0),
      leash_range: 40.0,
      respawn_time: 60_000,
      xp_reward: level * 10,
      loot_table_id: nil,
      damage_min: damage_min,
      damage_max: damage_max,
      attack_speed: 2000
    }

    display_info =
      if spawn_def[:display_info] && spawn_def.display_info > 0,
        do: spawn_def.display_info,
        else: template.display_info

    # outfit_group_id names the creature's clothing group; the packet carries
    # one of its Creature2OutfitInfo ids
    outfit_info =
      if spawn_def[:outfit_info] && spawn_def.outfit_info > 0,
        do: spawn_def.outfit_info,
        else:
          BezgelorData.Store.outfit_info_for_group(
            Map.get(creature_data, :outfit_group_id, 0),
            :rand.uniform()
          )

    {:ok, template, display_info, outfit_info}
  end

  defp get_creature_name(creature_data) do
    case BezgelorData.get_text(Map.get(creature_data, :name_text_id, 0)) do
      {:ok, text} -> text
      :error -> "Creature #{Map.get(creature_data, :id, 0)}"
    end
  end

  defp tier_to_level(tier_id) do
    case tier_id do
      1 -> Enum.random(1..10)
      2 -> Enum.random(10..20)
      3 -> Enum.random(20..35)
      4 -> Enum.random(35..50)
      _ -> Enum.random(1..50)
    end
  end

  defp calculate_max_health(tier_id, difficulty_id, level) do
    tier_mult =
      case tier_id do
        2 -> 1.5
        3 -> 2.0
        4 -> 3.0
        _ -> 1.0
      end

    difficulty_mult =
      case difficulty_id do
        2 -> 2.0
        3 -> 5.0
        4 -> 10.0
        _ -> 1.0
      end

    round((50 + level * 20) * tier_mult * difficulty_mult)
  end

  defp calculate_damage(level, difficulty_id) do
    mult =
      case difficulty_id do
        2 -> 1.5
        3 -> 2.0
        4 -> 3.0
        _ -> 1.0
      end

    {round((5 + level) * mult), round((10 + level * 2) * mult)}
  end

  defp archetype_to_ai_type(30), do: :passive
  defp archetype_to_ai_type(31), do: :defensive
  defp archetype_to_ai_type(_), do: :aggressive

  # The Faction2 of the creature's own Creature2 row, for a spawn that names none
  # (a script's wave, an event's units): without it the entity had faction 0, which
  # `ServerEntityCreate.creature_factions/1` turns into 219, friendly to everyone:
  # the Soldier holdouts' attackers and the public events' units could not be hurt
  # (the first day-one run: 20 to 30 fights a run that did no damage for 60 s).
  defp creature2_faction(creature_id) do
    case BezgelorData.Store.get_creature_full(creature_id) do
      {:ok, %{factionId: faction}} when is_integer(faction) and faction > 0 -> faction
      _ -> nil
    end
  end

  defp faction_to_int(:hostile), do: 0
  defp faction_to_int(:neutral), do: 1
  defp faction_to_int(:friendly), do: 2
  defp faction_to_int(_), do: 0

  # -- helpers ----------------------------------------------------------------------

  defp put(cs, creature_state),
    do: %{cs | creatures: Map.put(cs.creatures, creature_state.entity.guid, creature_state)}

  # A moving creature's entity.position is where its current leg ends (the client
  # animates the leg from one command); spells and other readers want where it
  # is now.
  defp at_current_position(creature_state, now),
    do:
      put_in(creature_state.entity.position, CreatureCombat.current_position(creature_state, now))

  defp health_update(guid, health) do
    {:server_entity_health_update,
     encode_packet(%BezgelorProtocol.Packets.World.ServerEntityHealthUpdate{
       unit_id: guid,
       health: health
     })}
  end

  defp combat_state(guid, in_combat) do
    {:server_unit_entered_combat,
     encode_packet(%BezgelorProtocol.Packets.World.ServerUnitEnteredCombat{
       unit_id: guid,
       in_combat: in_combat
     })}
  end

  defp death_state(guid, dead, rez_health) do
    {:server_entity_death_state,
     encode_packet(%BezgelorProtocol.Packets.World.ServerEntityDeathState{
       unit_id: guid,
       dead: dead,
       rez_health: rez_health
     })}
  end

  defp encode_packet(%module{} = packet) do
    {:ok, writer} = module.write(packet, BezgelorProtocol.PacketWriter.new())
    BezgelorProtocol.PacketWriter.to_binary(writer)
  end

  # Only players who were sent a creature know its unit id; anyone else would
  # report "Unhandled network message" (see BezgelorWorld.CreatureViewers).
  defp broadcast_to_viewers(creature_guid, {opcode, data}) do
    creature_guid
    |> CreatureViewers.viewers()
    |> Enum.each(&BezgelorProtocol.Connection.send_packet(&1, opcode, data))
  end

  defp broadcast_entity_commands(creature_guid, commands) do
    case CreatureViewers.viewers(creature_guid) do
      [] ->
        :ok

      viewers ->
        packet_data = CreatureMovement.encode(creature_guid, commands)

        Enum.each(
          viewers,
          &BezgelorProtocol.Connection.send_packet(&1, :server_entity_command, packet_data)
        )
    end
  end

  # One invisible NonPlayer unit per harvest node, at the node's position: it
  # carries Activate spell 1817, which is what the client builds the "F" prompt
  # from. Its spawn_def names the node's creature id (`harvest_companion`) so
  # Harvest.gather/5 finds the node it stands on.
  defp spawn_harvest_companions(cs, spawns) do
    spawns
    |> Enum.filter(&(Map.get(&1, :entity_type) == @harvest_unit))
    |> Enum.reduce(cs, fn s, cs ->
      def_ = %{
        entity_type: 0,
        creature_id: @harvest_companion,
        position: s.position,
        rotation: {0.0, 0.0, 0.0},
        area_id: Map.get(s, :area_id, 0),
        display_info: @invisible_display,
        outfit_info: 0,
        faction1: 0,
        faction2: 0,
        respawn_time_ms: 0,
        designed: true,
        harvest_companion: s.creature_id
      }

      case spawn_dynamic(cs, def_) do
        {{:ok, _guid}, cs} -> cs
        {_err, cs} -> cs
      end
    end)
  end
end
