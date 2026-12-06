defmodule BezgelorWorld.Zone.Harvest do
  @moduledoc """
  Gathering inside a zone instance: HarvestUnit (entity type 5) nodes are
  spawned with the zone's object spawns (`Zone.Creatures`, from NexusForever's
  world database: 1,898 in world 51, 1,619 in 22, 1,498 in 1061). A player
  who uses one (ClientActivateUnit, ClientActivateUnitCast or
  ClientEntityInteract on the node) harvests it when:

    * it is a node (Creature2.tradeskillHarvestingInfoId) still standing, and
      the player is alive and within reach (`BezgelorWorld.Interaction.range/0`);
    * the player meets the node's TradeskillHarvestingInfo prerequisite [client
      `Unit:CanBeHarvestedBy`]: e.g. 8038 "Mining tier 1", 35190 "Mining tier 2
      and level 15 or more" (PrerequisiteType 19 TradeSkillProfession and 1 Level,
      `BezgelorWorld.Spell.Prerequisite`). Nodes with no prerequisite (the
      Fallen Trees of "A Fiery Escape", farming plants) are free to all.

  Then the node's quest and path credit is given (the zone's activation
  hooks), the node disappears for everyone (ServerEntityDestroy) and comes back
  after a designed 3 to 5 minutes, its yield (`BezgelorWorld.Harvest.Yields`)
  drops as loot pinatas for the harvester (`Zone.Loot.harvested/4`, the F5
  framework; materials go to the supply satchel on pickup), and the
  harvester's gathering tradeskill gets its tier's XP
  (`BezgelorWorld.Tradeskills.award_xp/4`).

  Nodes of a residence's harvest plugs (`Zone.HousingPlugs`) go through the same
  flow, with two additions: only the owner, roommates and neighbours may gather
  them, and a neighbour's yield is split with the owner by the residence's
  harvest or garden split.

  The zone calls `used/4` from its activation hooks and `respawn/2` from the
  `{:harvest_respawn, spawn_def}` timer, which dies with the zone.
  """

  alias BezgelorCore.Entity
  alias BezgelorData.Tradeskills, as: Data
  alias BezgelorProtocol.Connection
  alias BezgelorWorld.{Interaction, Tradeskills}
  alias BezgelorWorld.Harvest.{Tools, Yields}
  alias BezgelorWorld.Spell.Prerequisite
  alias BezgelorWorld.Tradeskills.Rules
  alias BezgelorWorld.Zone.{Creatures, HousingPlugs, Loot}
  alias Bezgelor.Events

  require Logger

  @harvest_unit 5
  @respawn_ms {180_000, 300_000}

  @doc "The respawn range of a gathered node, in ms (designed)."
  def respawn_range, do: @respawn_ms

  @doc """
  `guid` used unit `unit_id`. Does nothing unless it is a harvest node.
  `credit` is called with `(state, guid, unit_id)` before the node goes, to
  give the activation credit (quests, paths) the zone's other paths don't.
  """
  @spec used(map(), non_neg_integer(), non_neg_integer(), (map(), non_neg_integer(), non_neg_integer() -> map())) :: map()
  def used(state, guid, unit_id, credit \\ fn s, _, _ -> s end) do
    gather(state, guid, unit_id, credit, true)
  end

  @doc """
  A HarvestUnit destroyed by weapon damage still yields its gathering materials.
  Unlike an ordinary activation, destroying the node does not require an equipped
  gathering tool; its profession/level prerequisite is still enforced.
  """
  def destroyed(state, guid, unit_id, credit \\ fn s, _, _ -> s end) do
    gather(state, guid, unit_id, credit, false)
  end

  defp gather(state, guid, unit_id, credit, require_tool?) do
    case Creatures.get(state.zone_creatures, unit_id, now()) do
      %{spawn_def: %{entity_type: @harvest_unit} = spawn_def, entity: %Entity{} = node} ->
        harvest(state, guid, node, spawn_def, credit, require_tool?)

      _ ->
        state
    end
  rescue
    error ->
      Logger.error("[Harvest] #{unit_id} by #{guid} failed: #{Exception.format(:error, error, __STACKTRACE__)}")
      state
  end

  defp harvest(state, guid, node, spawn_def, credit, require_tool?) do
    info = Data.harvest_node(node.creature_id)

    with %{character: %{id: cid} = character, connection: conn} <- state.player_info[guid] || {:error, :not_here},
         %Entity{position: position, health: h} when is_integer(h) and h > 0 <- state.entities[guid] || {:error, :dead},
         true <- (state.player_info[guid][:ghost] == nil) || {:error, :dead},
         true <- Interaction.distance(position, node.position) <= Interaction.range() || {:error, :out_of_range},
         tiers = Tradeskills.tiers(cid),
         true <- can_harvest?(info, character, tiers) || {:error, :tradeskill_tier},
         :ok <- HousingPlugs.permit(state, guid, spawn_def),
         :ok <- if(require_tool?, do: tool_check(cid, info), else: :ok) do
      state = credit.(state, guid, node.guid)
      zone_creatures = Creatures.remove(state.zone_creatures, node.guid)
      state = %{state | zone_creatures: zone_creatures}
      schedule_respawn(spawn_def)

      # A node on a residence's plot: a neighbour's yield is split with the owner.
      drops = state |> HousingPlugs.harvested(guid, spawn_def, Yields.roll(info))
      state = Loot.harvested(state, guid, node, drops)

      {ts, tier} = if info, do: {info.tradeskill_id, info.tier}, else: {nil, nil}
      {xp, packets} = if ts, do: Tradeskills.award_xp(cid, ts, Rules.harvest_xp(ts, tier), :harvest), else: {0, []}
      Enum.each(packets, &send_packet(conn, &1))

      Events.emit(:harvest_gathered, %{
        character_id: cid,
        creature_id: node.creature_id,
        tradeskill_id: ts,
        tier: tier,
        drops: Enum.map(drops, &[&1.item_id, &1.count]),
        xp: xp,
        zone_id: state.zone_id
      })

      :telemetry.execute([:bezgelor, :harvest, :gathered], %{count: 1, xp: xp}, %{tradeskill_id: ts, tier: tier})

      Logger.info(
        "[Harvest] #{Map.get(character, :name) || cid} gathered #{node.name || node.creature_id} (#{node.guid}): " <>
          "#{length(drops)} drops, #{xp} XP",
        character_id: cid,
        zone_id: state.zone_id
      )

      state
    else
      {:error, reason} ->
        # (The character is an Ecto struct in the real game: no Access.)
        cid = state.player_info |> Map.get(guid, %{}) |> Map.get(:character) |> then(&(&1 && Map.get(&1, :id)))
        Logger.warning("[Harvest] #{cid || guid} can't gather #{node.creature_id} (#{node.guid}): #{reason}", zone_id: state.zone_id)
        Events.emit(:harvest_refused, %{character_id: cid, creature_id: node.creature_id, reason: reason})
        tell(state, guid, reason, info)
        state

      _ ->
        state
    end
  end

  # The tool in the Tool slot must be one for the node's tradeskill, of its tier
  # (BezgelorWorld.Harvest.Tools; off with `:require_gathering_tool` false).
  defp tool_check(cid, info) do
    if Tools.required?() do
      equipped = BezgelorDb.Inventory.get_items(cid, :equipped)
      Tools.check(info, Tools.equipped_tool(equipped))
    else
      :ok
    end
  end

  # Tell the player why a node refused them when the reason is theirs to fix.
  defp tell(state, guid, reason, info) when reason in [:no_tool, :tool_tier] do
    text =
      case reason do
        :no_tool -> "You need a #{tool_name(info)} equipped in your tool slot to gather this."
        :tool_tier -> "Your #{tool_name(info)} is too weak for this node (tier #{info.tier})."
      end

    with %{connection: conn} <- state.player_info[guid] do
      send_packet(conn, BezgelorProtocol.Packets.World.Chat.ServerChat.system(text))
    end
  end

  defp tell(_state, _guid, _reason, _info), do: :ok

  defp tool_name(%{tradeskill_id: 13}), do: "Laser Pickaxe"
  defp tool_name(%{tradeskill_id: 15}), do: "Laser Chainsaw"
  defp tool_name(%{tradeskill_id: 18}), do: "Relic Blaster"
  defp tool_name(_), do: "gathering tool"

  @doc """
  Can a character (`%{level}`) with these tradeskill tiers gather a node
  (`BezgelorData.Tradeskills.harvest_node/1`, nil for a node without harvesting
  info)? Pure.
  """
  @spec can_harvest?(map() | nil, map(), %{non_neg_integer() => non_neg_integer()}) :: boolean()
  def can_harvest?(nil, _character, _tiers), do: true
  def can_harvest?(%{prerequisite_id: 0}, _character, _tiers), do: true

  def can_harvest?(%{prerequisite_id: id}, character, tiers),
    do: Prerequisite.met?(id, %{level: Map.get(character, :level, 1), tradeskills: tiers})

  @doc "A gathered node comes back (the `{:harvest_respawn, spawn_def}` timer)."
  @spec respawn(map(), map()) :: map()
  def respawn(state, %{housing: _} = spawn_def), do: HousingPlugs.respawn(state, spawn_def)

  def respawn(state, spawn_def) do
    {_, zone_creatures} = Creatures.spawn_dynamic(state.zone_creatures, spawn_def)
    %{state | zone_creatures: zone_creatures}
  end

  defp schedule_respawn(spawn_def) do
    {low, high} = @respawn_ms
    Process.send_after(self(), {:harvest_respawn, spawn_def}, Enum.random(low..high))
  end

  defp send_packet(conn, %module{} = packet) do
    {:ok, writer} = module.write(packet, BezgelorProtocol.PacketWriter.new())
    Connection.send_packet(conn, module.opcode(), BezgelorProtocol.PacketWriter.to_binary(writer))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
