defmodule BezgelorWorld.Path.Settler do
  @moduledoc """
  Settler missions, the rules (pure): hubs and their improvements (Hub 19),
  projects (Infrastructure 21), civil service (Mayor 25), public safety
  (Sheriff 26); caches (Scout 27) are explorer nodes. NexusForever has none.

  From the client: PathSettlerHub (missionCount, resource items),
  PathSettlerImprovementGroup (the depot creature, contributionValue +
  perTierBonusContributionValue, durationPerBundleMs, maxBundleCount, tiers),
  PathSettlerImprovement (resource costs per tier, spell4IdDisplay - the
  improvement's effect: a buff, a vendor, a mailbox...), PathSettlerInfrastructure
  (depot, resource creatures and their carry spells, maxStackCount, count),
  PathSettlerMayor (tasks at places), PathSettlerSheriff (quests). The client's
  GetNumCompleted counts a Hub's or a project's flags as a number (so a hub's
  progress is the contribution value built, up to missionCount) and the
  Mayor's and Sheriff's as checklist bits.

  Designed (docs/design/designed-values.md, "Paths"):

    * resources: Settler resource nodes ("<item> - Common Settler Resource"
      creatures, which have no spawns in the data) are placed at each hub's
      resource map places, or #{6} in a ring of #{35} units around each depot
      when it has none; activating one gives one resource item (any path, as
      the items are ordinary items; only Settlers see the missions); it comes
      back after #{60} s;
    * building a tier takes its resource costs from the bags; it lasts
      durationPerBundleMs, and building it again while it stands adds a bundle
      (up to maxBundleCount); its spell4IdDisplay is cast on players near the
      depot (within #{30} units) when built and every #{30} s while it stands
      (buff stations), as live improvements buffed passers-by;
    * the build credits the builder's hub mission with the group's
      contribution (contributionValue + perTierBonusContributionValue x tier),
      and a civil service task whose place is within #{15} units of the depot;
    * BuildResult codes: 0 built, 1 refused (not enough resources, no such
      tier, unknown group).
    * projects: activating a project resource creature adds one stack (up to
      maxStackCount) and casts its carry spell; turning in at the project's
      depot builder credits the mission with the stacks and the zone's project
      with them, `count` stacks building it (ServerPathSettlerInfrastructureUpdated
      percent; Built at 100%).
  """

  alias BezgelorData.Paths, as: PathData

  @hub 19
  @infrastructure 21
  @mayor 25
  @sheriff 26

  @ring_count 6
  @ring_radius 35.0
  @node_respawn_ms 60_000
  @buff_range 30.0
  @buff_pulse_ms 30_000
  @mayor_range 15.0

  @ok 0
  @refused 1

  def hub_type, do: @hub
  def infrastructure_type, do: @infrastructure
  def mayor_type, do: @mayor
  def sheriff_type, do: @sheriff
  def node_respawn_ms, do: BezgelorCore.TimeScale.scale_ms(:respawn, @node_respawn_ms)
  def buff_range, do: @buff_range
  def buff_pulse_ms, do: @buff_pulse_ms
  def result_ok, do: @ok
  def result_refused, do: @refused

  @doc "Resource items of a hub (non-zero item2IdResource00-02)."
  def resource_items(hub) when is_map(hub),
    do: for(i <- 0..2, item = Map.get(hub, :"item2IdResource0#{i}", 0), item > 0, do: item)

  def resource_items(_), do: []

  @doc """
  The resource items of a hub that get gatherable nodes in a zone: the first resource item,
  when a "Common Settler Resource" creature is known for it (`PathData.resource_node/1`), else
  none. `Zone.PathHooks` places nodes for these items only.
  """
  @spec node_items(map()) :: [non_neg_integer()]
  def node_items(hub) do
    hub
    |> resource_items()
    |> Enum.filter(&(is_integer(PathData.resource_node(&1))))
  end

  @doc """
  Where a hub's resource nodes go: its resource map places (WorldLocation2
  `{id, position}`), else a ring around each of its depots (`depots` maps a
  depot creature id to its positions; `height_fun.(x, z)` is the terrain height the ring's nodes stand on).
  """
  @spec node_places(map(), %{non_neg_integer() => [tuple()]}, (number(), number() -> number() | nil)) ::
          [{float(), float(), float()}]
  def node_places(hub, depots, height_fun \\ fn _x, _z -> nil end),
    do: node_places(hub, depots, height_fun, 0)

  @doc "Where the nodes for resource slot `index` (0..2) of a hub go."
  @spec node_places(map(), %{non_neg_integer() => [tuple()]}, (number(), number() -> number() | nil), 0..2) ::
          [{float(), float(), float()}]
  def node_places(hub, depots, height_fun, index) when index in 0..2 do
    places =
      for l <- 0..3,
          id = Map.get(hub, :"worldLocation2IdMapResource0#{index}Loc0#{l}", 0),
          id > 0,
          {:ok, wl} <- [BezgelorData.Store.get(:world_locations, id)],
          uniq: true,
          do: {wl.position0, wl.position1, wl.position2}

    if places != [] do
      places
    else
      for group <- PathData.improvement_groups(hub.id),
          {x, y, z} <- Map.get(depots, group.creature2IdDepot, []),
          i <- 0..(@ring_count - 1) do
        # Rotate each resource ring by half a node interval so different
        # resources do not occupy exactly the same six positions.
        angle = 2 * :math.pi() * (i + index * 0.5) / @ring_count
        rx = x + @ring_radius * :math.cos(angle)
        rz = z + @ring_radius * :math.sin(angle)
        {rx, ground(height_fun.(rx, rz), y), rz}
      end
      |> Enum.uniq()
    end
  end

  # A ring node stands on the terrain under it. The depot's own height is only a stand-in: on a slope a
  # node at the depot's height is buried or floats (3 to 5 m at the Everstar Grove and Levian Bay hubs,
  # prod reports 51, 98, 147), and a depot inside a structure or underground (hub 128's depot is 258 m
  # below the terrain) keeps its own height, as does a map with no terrain.
  @ground_limit 12.0
  defp ground(terrain, depot_y) when is_number(terrain) and abs(terrain - depot_y) <= @ground_limit, do: terrain / 1
  defp ground(_terrain, depot_y), do: depot_y

  @doc "The PathSettlerImprovement row of a group's tier, or nil."
  def tier(group, tier) when tier in 0..3 do
    case Map.get(group, :"pathSettlerImprovementIdTier0#{tier}", 0) do
      0 -> nil
      id -> PathData.row(:improvement, id)
    end
  end

  def tier(_group, _tier), do: nil

  @doc "Resource costs `[{item_id, count}]` of building a tier in a hub."
  def costs(hub, improvement) do
    items = resource_items(hub)

    for {item, i} <- Enum.with_index(items),
        count = Map.get(improvement, :"countResource0#{i}", 0),
        count > 0,
        do: {item, count}
  end

  @doc "Contribution a build of `tier` makes to the hub mission."
  def contribution(group, tier),
    do:
      max(
        Map.get(group, :contributionValue, 1) +
          Map.get(group, :perTierBonusContributionValue, 0) * tier,
        1
      )

  @doc "Duration (ms) one bundle of a group lasts."
  def bundle_ms(group) do
    case Map.get(group, :durationPerBundleMs, 0) do
      ms when ms > 0 -> ms
      _ -> 300_000
    end
  end

  @doc """
  A group's standing improvement after a build at `now`: a new one lasts one
  bundle; building the standing tier again adds a bundle (up to
  maxBundleCount); another tier replaces it.
  """
  @spec built(map() | nil, map(), non_neg_integer(), non_neg_integer(), String.t()) :: map()
  def built(current, group, tier, now, builder) do
    ms = bundle_ms(group)
    max_bundles = max(Map.get(group, :maxBundleCount, 1), 1)

    case current do
      %{tier: ^tier, expires_at: at, bundles: b} = cur when at > now ->
        bundles = min(b + 1, max_bundles)
        remaining = min(at - now + ms, bundles * ms)

        %{
          cur
          | bundles: bundles,
            expires_at: now + remaining,
            owners: Enum.uniq([builder | cur.owners]) |> Enum.take(5)
        }

      _ ->
        %{group_id: group.id, tier: tier, bundles: 1, expires_at: now + ms, owners: [builder]}
    end
  end

  @doc "The civil service task bits a build at a depot at `position` completes."
  @spec mayor_bits(map(), {number(), number(), number()}) :: [non_neg_integer()]
  def mayor_bits(%{objectId: id}, {x, y, z}) do
    case PathData.row(:mayor, id) do
      nil ->
        []

      mayor ->
        for i <- 0..7,
            Map.get(mayor, :"localizedTextId0#{i}", 0) != 0,
            loc = Map.get(mayor, :"worldLocation2Id0#{i}", 0),
            loc > 0,
            {:ok, wl} <- [BezgelorData.Store.get(:world_locations, loc)],
            (wl.position0 - x) * (wl.position0 - x) + (wl.position2 - z) * (wl.position2 - z) <=
              @mayor_range * @mayor_range,
            abs(wl.position1 - y) <= 25,
            do: i
    end
  end

  @doc "The public safety bit a completed quest sets, or nil."
  def sheriff_bit(%{objectId: id}, quest_id) do
    case PathData.row(:sheriff, id) do
      nil -> nil
      sheriff -> Enum.find(0..7, &(Map.get(sheriff, :"quest2IdSheriff0#{&1}", 0) == quest_id))
    end
  end

  @doc "A project's row and its resource creatures `[{index, creature_id, spell, max_stack}]`."
  def project(%{objectId: id}) do
    case PathData.row(:infrastructure, id) do
      nil ->
        nil

      row ->
        resources =
          for i <- 0..2,
              creature = Map.get(row, :"creature2IdResource0#{i}", 0),
              creature > 0,
              do:
                {i, creature, Map.get(row, :"spell4IdResource0#{i}", 0),
                 max(Map.get(row, :"maxStackCountResource0#{i}", 1), 1)}

        %{row: row, resources: resources, depot: row.creature2IdDepot, count: max(row.count, 1)}
    end
  end
end
