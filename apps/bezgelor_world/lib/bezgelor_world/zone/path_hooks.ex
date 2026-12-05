defmodule BezgelorWorld.Zone.PathHooks do
  @moduledoc """
  What the zone instance does for the path mission systems that need more than
  one player's state - spawns, zone-wide improvements, the scanbot - one call
  per event (the instance holds no logic of its own, like
  `BezgelorWorld.Zone.ServiceHooks`). A player's mission progress itself is
  `BezgelorWorld.Zone.PlayerPaths`, reached through the instance's `effect`
  (`{:path_update, guid, fun}`, `{:path_mission, guid, mission_id, step}`).

    * Soldier: activating a holdout beacon starts the holdout script
      (`BezgelorWorld.Scripts.PathHoldout`, `{:path_holdout, mission_id}`) or
      joins it.
    * Scientist: the scanbot (a passive pet) and target scans
      (`BezgelorWorld.Path.Scientist`), datacubes, experimentation.
    * Explorer: nodes reached (client report and movement), cartography
      subzones, scavenger hunts, power maps, doors (`BezgelorWorld.Path.Explorer`).
    * Settler: resource nodes, depots and improvements with their buffs,
      projects, civil service and public safety (`BezgelorWorld.Path.Settler`).

  Zone-wide state lives in `state.path_hooks` (`new/0`). Logging is tagged
  `[Path]`; telemetry is `[:bezgelor, :path, ...]`.
  """

  require Logger

  alias BezgelorCore.Entity
  alias BezgelorData.Paths, as: PathData
  alias BezgelorProtocol.{Connection, PacketWriter}
  alias BezgelorProtocol.Packets.World, as: W
  alias BezgelorWorld.Path.{Explorer, Missions, Scientist, Settler}
  alias BezgelorWorld.Scripts.PathHoldout
  alias BezgelorWorld.Zone.{Creatures, Pets, PlayerPaths, ScriptHooks}

  @tick_ms 1_000
  @scanbot_spell 0
  @interact_range 15.0
  @scan_types [2, 14, 20, 23]

  @type effect :: (map(), tuple() -> map())

  @doc "The initial `state.path_hooks`."
  def new do
    %{
      next_tick: nil,
      scanbots: %{},
      scanned: %{},
      nodes: %{},
      hunts: %{},
      datacubes: %{},
      experiments: %{},
      stacks: %{},
      settler: %{
        spawned: MapSet.new(),
        resource_nodes: %{},
        respawns: [],
        improvements: %{},
        next_pulse: nil,
        projects: %{},
        project_nodes: %{}
      }
    }
  end

  defp hooks(state), do: Map.get(state, :path_hooks) || new()
  defp put(state, hooks), do: Map.put(state, :path_hooks, hooks)

  # ---------------------------------------------------------------------------
  # Players

  @doc "A player entered the zone (after its episodes were sent): settler spawns, build status."
  def entered(state, guid, effect) do
    with %{path: %{active: 1, episode: episode}} = info when is_integer(episode) <-
           state.player_info[guid] do
      state = spawn_settler(state, episode, info, effect)
      send_build_statuses(state, guid, episode, info)
      state
    else
      _ -> state
    end
  end

  @doc "A player left the zone: its scanbot and session state go."
  def left(state, guid) do
    h = hooks(state)

    put(state, %{
      h
      | scanbots: Map.delete(h.scanbots, guid),
        scanned: Map.delete(h.scanned, guid),
        nodes: Map.delete(h.nodes, guid),
        hunts: Map.delete(h.hunts, guid),
        datacubes: Map.delete(h.datacubes, guid),
        experiments: Map.delete(h.experiments, guid),
        stacks: Map.delete(h.stacks, guid)
    })
  end

  @doc "The player moved: explorer and scout nodes it reached."
  def moved(state, guid, position, effect) do
    case node_cache(state, guid) do
      {state, []} ->
        state

      {state, entries} ->
        {reached, kept} =
          Enum.split_with(entries, fn {_mission, _index, node} ->
            Explorer.at_node?(node, position)
          end)

        if reached == [] do
          state
        else
          h = hooks(state)

          state =
            put(state, %{h | nodes: Map.update!(h.nodes, guid, fn {ep, _} -> {ep, kept} end)})

          Enum.reduce(reached, state, fn {mission, index, _node}, state ->
            Logger.info("[Path] #{guid} reached node #{index} of mission #{mission}")

            :telemetry.execute([:bezgelor, :path, :explorer, :node], %{count: 1}, %{
              mission_id: mission
            })

            effect.(state, {:path_mission, guid, mission, {:bit, index}})
          end)
        end
    end
  end

  # The player's open node missions [{mission, index, node}], cached per episode.
  defp node_cache(state, guid) do
    h = hooks(state)
    info = state.player_info[guid]
    episode = get_in(info || %{}, [:path, :episode])

    case Map.get(h.nodes, guid) do
      {^episode, entries} ->
        {state, entries}

      _ when is_map(info) ->
        entries =
          for {row, progress} <- PlayerPaths.open_missions(info, Explorer.node_types()),
              {index, node} <- Explorer.nodes(row),
              not Missions.bit?(progress, index),
              do: {row.id, index, node}

        {put(state, %{h | nodes: Map.put(h.nodes, guid, {episode, entries})}), entries}

      _ ->
        {state, []}
    end
  end

  @doc "ClientZoneChange: cartography (ExploreZone) subzones."
  def zone_entered(state, guid, world_zone_id, effect) do
    case state.player_info[guid] do
      %{} = info ->
        state = forget_nodes(state, guid)

        Enum.reduce(
          PlayerPaths.open_missions(info, [Explorer.explore_zone_type()]),
          state,
          fn {row, progress}, state ->
            case Explorer.explore_step(row, progress, world_zone_id) do
              nil -> state
              step -> effect.(state, {:path_mission, guid, row.id, step})
            end
          end
        )

      _ ->
        state
    end
  end

  defp forget_nodes(state, guid),
    do: put(state, %{hooks(state) | nodes: Map.delete(hooks(state).nodes, guid)})

  @doc "A player's quest log changed: public safety (Sheriff) quests completed."
  def quests_changed(state, guid, old_log, new_log, effect) do
    completed = completed_quests(new_log) -- completed_quests(old_log)

    with [_ | _] <- completed, %{path: %{active: 1}} = info <- state.player_info[guid] do
      Enum.reduce(PlayerPaths.open_missions(info, [Settler.sheriff_type()]), state, fn {row, _},
                                                                                       state ->
        Enum.reduce(completed, state, fn quest, state ->
          case Settler.sheriff_bit(row, quest) do
            nil -> state
            bit -> effect.(state, {:path_mission, guid, row.id, {:bit, bit}})
          end
        end)
      end)
    else
      _ -> state
    end
  end

  # Quests whose state is Completed (3) in a quest log.
  defp completed_quests(%{quests: quests}),
    do: for({id, %{state: 3}} <- quests, do: id)

  defp completed_quests(%{completed: completed}) when is_list(completed), do: completed
  defp completed_quests(_), do: []

  # ---------------------------------------------------------------------------
  # Units: activation / interaction and kills

  @doc """
  The player activated or interacted with unit `unit_id` (Creature2
  `creature_id`): holdout beacons, settler resource nodes and depots, project
  resources and builders, datacubes, experiments, hunt starts and clues, doors.
  """
  def activated(state, guid, unit_id, creature_id, effect) when is_integer(creature_id) do
    case state.player_info[guid] do
      %{path: %{active: path}} = info ->
        state
        |> holdout_beacon(guid, info, unit_id, creature_id, effect)
        |> soldier_beacon(guid, info, unit_id, creature_id, effect)
        |> resource_node(guid, unit_id, effect)
        |> settler_depot(guid, info, unit_id, creature_id, path)
        |> project_unit(guid, info, unit_id, creature_id, effect)
        |> datacube(guid, info, creature_id, effect)
        |> experiment(guid, info, unit_id, creature_id)
        |> hunt_unit(guid, info, unit_id, creature_id, :activate, effect)
        |> door(guid, info, creature_id, effect)

      _ ->
        state
    end
  end

  def activated(state, _guid, _unit_id, _creature_id, _effect), do: state

  @doc "The player got kill credit for `creature_id` (unit `unit_id`): hunt drop clues, doors."
  def killed(state, guid, unit_id, creature_id, effect) do
    case state.player_info[guid] do
      %{path: %{active: 3}} = info ->
        state
        |> hunt_unit(guid, info, unit_id, creature_id, :kill, effect)
        |> door(guid, info, creature_id, effect)

      _ ->
        state
    end
  end

  # -- Soldier holdouts ------------------------------------------------------------------

  defp holdout_beacon(state, guid, info, unit_id, creature_id, effect) do
    case PathData.holdout_for_beacon(creature_id) do
      mission when is_integer(mission) ->
        if Enum.any?(PlayerPaths.open_missions(info, [0]), fn {row, _} -> row.id == mission end) do
          start_holdout(state, guid, mission, unit_id, effect)
        else
          # Not silent: a beacon that does nothing is the first thing a tester reports.
          Logger.info("[Path] #{guid} used the beacon of holdout #{mission} (creature #{creature_id}), but the mission isn't open for them")
          state
        end

      _ ->
        state
    end
  end

  # The beacon of an Assassinate / Demolition / Rescue / SWAT mission
  # (Creature2.pathMissionIdSoldier; the client's "F - Activate Beacon",
  # LocalizedEnum ActivationPrompt_SoldierBeacon): the mission starts. Until
  # 2026-10-14 only holdout beacons did anything, so these were silent.
  defp soldier_beacon(state, guid, info, unit_id, creature_id, effect) do
    case PathData.soldier_mission_for_beacon(creature_id) do
      mission when is_integer(mission) ->
        if Enum.any?(PlayerPaths.open_missions(info, [4, 5, 6, 7]), fn {row, _} -> row.id == mission end) do
          effect.(state, {:path_update, guid, &PlayerPaths.start_mission(&1, mission, unit_id)})
        else
          Logger.info(
            "[Path] #{guid} used the beacon of Soldier mission #{mission} (creature #{creature_id}), but the mission isn't open for them"
          )

          state
        end

      _ ->
        state
    end
  end

  @doc """
  Start holdout `mission` for Soldier `guid` (beacon `beacon` or nil: at the
  mission's place), or join the one running. The nearby Soldiers with the
  mission open join at the start.
  """
  def start_holdout(state, guid, mission, beacon, effect) do
    key = {:path_holdout, mission}

    cond do
      ScriptHooks.running?(state, key) ->
        Logger.info("[Path] #{guid} joined holdout #{mission}")
        ScriptHooks.signal(state, key, {:join, guid}, nil, effect)

      plan = PathData.holdout(mission) ->
        position =
          case beacon && Creatures.get(state.zone_creatures, beacon, now()) do
            %{entity: %{position: p}} ->
              p

            _ ->
              if(plan.location, do: plan.location.position, else: state.entities[guid].position)
          end

        participants =
          for {g, %{path: %{active: 0}} = i} <- state.player_info,
              %Entity{position: p} <- [state.entities[g]],
              g == guid or distance(p, position) <= BezgelorWorld.Path.Holdout.join_range(),
              Enum.any?(PlayerPaths.open_missions(i, [0]), fn {row, _} -> row.id == mission end),
              do: g

        args = %{
          mission_id: mission,
          plan: plan,
          participants: Enum.uniq([guid | participants]),
          position: position,
          beacon: beacon
        }

        ScriptHooks.start(state, key, PathHoldout, args, beacon, effect)

      true ->
        Logger.warning("[Path] Holdout #{mission} has no plan; not started")
        state
    end
  end

  # -- Settler ---------------------------------------------------------------------------

  # Resource nodes and project resources for the hubs and projects of a Settler's episode (once per zone).
  defp spawn_settler(state, episode, info, effect) do
    rows = PathData.episode_missions(episode, Map.get(info.character, :faction_id))

    Enum.reduce(rows, state, fn row, state ->
      key = {row.pathMissionTypeEnum, row.objectId}

      cond do
        MapSet.member?(hooks(state).settler.spawned, key) ->
          state

        row.pathMissionTypeEnum == Settler.hub_type() ->
          state = mark_spawned(state, key)
          spawn_hub_nodes(state, row.objectId, effect)

        row.pathMissionTypeEnum == Settler.infrastructure_type() ->
          state = mark_spawned(state, key)
          spawn_project_nodes(state, row, effect)

        true ->
          state
      end
    end)
  end

  defp mark_spawned(state, key) do
    h = hooks(state)
    put(state, %{h | settler: %{h.settler | spawned: MapSet.put(h.settler.spawned, key)}})
  end

  defp spawn_hub_nodes(state, hub_id, effect) do
    case PathData.row(:settler_hub, hub_id) do
      %{} = hub ->
        depots = depot_positions(state)
        height = &BezgelorData.Terrain.height_at(state.zone_id, &1, &2)
        supported = Settler.node_items(hub)

        missing = Enum.reject(Settler.resource_items(hub), &(&1 in supported))

        if missing != [] do
          Logger.warning(
            "[Path] Settler hub #{hub_id}: no gatherable resource-node creature for items #{inspect(missing)}"
          )
        end

        hub
        |> Settler.resource_items()
        |> Enum.with_index()
        |> Enum.filter(fn {item, _index} -> item in supported end)
        |> Enum.reduce(state, fn {item, index}, state ->
          creature = PathData.resource_node(item)
          places = Settler.node_places(hub, depots, height, index)

          Logger.info(
            "[Path] Settler hub #{hub_id}: #{length(places)} resource nodes of item #{item} (creature #{creature})"
          )

          Enum.reduce(places, state, &spawn_resource_node(&2, creature, item, &1, effect))
        end)

      _ ->
        state
    end
  end

  defp spawn_resource_node(state, creature, item, place, effect) do
    case spawn(state, creature, place, effect) do
      {state, nil} ->
        state

      {state, node_guid} ->
        h = hooks(state)

        nodes =
          Map.put(h.settler.resource_nodes, node_guid, %{
            item: item,
            creature: creature,
            place: place
          })

        put(state, %{h | settler: %{h.settler | resource_nodes: nodes}})
    end
  end

  defp resource_node(state, guid, unit_id, effect) do
    h = hooks(state)

    case Map.pop(h.settler.resource_nodes, unit_id) do
      {nil, _} ->
        state

      {node, nodes} ->
        respawn = {now() + Settler.node_respawn_ms(), node}

        state =
          put(state, %{
            h
            | settler: %{
                h.settler
                | resource_nodes: nodes,
                  respawns: [respawn | h.settler.respawns]
              }
          })

        state = despawn(state, unit_id)
        Logger.info("[Path] #{guid} gathered settler resource #{node.item}")

        :telemetry.execute([:bezgelor, :path, :settler, :resource], %{count: 1}, %{
          item_id: node.item
        })

        effect.(state, {:path_update, guid, &PlayerPaths.give_items(&1, [{node.item, 1}])})
    end
  end

  # Depot positions by creature id (its spawns in this zone).
  defp depot_positions(state) do
    state.zone_creatures
    |> Creatures.list()
    |> Enum.group_by(& &1.entity.creature_id, & &1.entity.position)
  end

  defp settler_depot(state, guid, info, unit_id, creature_id, 1) do
    case PathData.improvement_groups_for_depot(creature_id) do
      [] ->
        state

      groups ->
        ids = for g <- groups, Settler.tier(g, 0), do: g.id
        h = hooks(state)

        put_in(state, [:player_info, guid, :settler_depot], unit_id)
        |> tap(fn _ ->
          send_to(info, %W.ServerPathSettlerBuildInvoke{
            settler_hub_unit_id: unit_id,
            path_settler_improvement_group_ids: ids
          })

          for g <- groups,
              standing = h.settler.improvements[g.id],
              do: send_to(info, depot_info(unit_id, g, standing))
        end)
    end
  end

  defp settler_depot(state, _guid, _info, _unit_id, _creature_id, _path), do: state

  @doc """
  ClientPathSettlerImprovementBuildTier: build `tier` of `group_id` at the
  depot the player opened (it must be within reach): costs from the bags,
  the improvement stands for a bundle, its spell is cast around the depot,
  the hub mission and civil service tasks advance.
  """
  def build(state, guid, group_id, tier, effect) do
    with %{} = info <- state.player_info[guid],
         %{path: %{active: 1}} <- info,
         depot when is_integer(depot) <- Map.get(info, :settler_depot),
         %{entity: %{position: depot_pos, creature_id: depot_creature}} <-
           Creatures.get(state.zone_creatures, depot, now()),
         %Entity{position: pos} <- state.entities[guid],
         true <- distance(pos, depot_pos) <= @interact_range * 2,
         %{} = group <- PathData.row(:improvement_group, group_id),
         true <- group.creature2IdDepot == depot_creature,
         %{} = improvement <- Settler.tier(group, tier),
         %{} = hub <- PathData.row(:settler_hub, group.pathSettlerHubId) do
      costs = Settler.costs(hub, improvement)

      case PlayerPaths.take_items(info, costs) do
        {:ok, info, packets} ->
          state = put_in(state.player_info[guid], info)
          deliver(info, packets)
          built(state, guid, info, depot, depot_pos, group, tier, improvement, effect)

        {:error, reason} ->
          Logger.warning(
            "[Path] #{guid} build of group #{group_id} tier #{tier} refused: #{reason}"
          )

          send_to(info, %W.ServerPathSettlerBuildResult{
            result: Settler.result_refused(),
            path_settler_improvement_group_id: group_id
          })

          state
      end
    else
      _ ->
        Logger.warning(
          "[Path] #{guid} build of group #{group_id} tier #{tier} refused: not at its depot"
        )

        with %{} = info <- state.player_info[guid],
             do:
               send_to(info, %W.ServerPathSettlerBuildResult{
                 result: Settler.result_refused(),
                 path_settler_improvement_group_id: group_id
               })

        state
    end
  end

  defp built(state, guid, info, depot, depot_pos, group, tier, improvement, effect) do
    now = now()
    h = hooks(state)
    name = Map.get(info.character, :name) || "Settler"
    standing = Settler.built(h.settler.improvements[group.id], group, tier, now, name)

    state =
      put(state, %{
        h
        | settler: %{
            h.settler
            | improvements: Map.put(h.settler.improvements, group.id, standing)
          }
      })

    Logger.info(
      "[Path] #{guid} built settler improvement #{group.id} tier #{tier} (#{standing.bundles} bundle(s))"
    )

    :telemetry.execute([:bezgelor, :path, :settler, :build], %{count: 1}, %{
      group_id: group.id,
      tier: tier
    })

    send_to(info, %W.ServerPathSettlerBuildResult{
      result: Settler.result_ok(),
      path_settler_improvement_group_id: group.id
    })

    broadcast_status(state, group, standing)
    broadcast_near(state, depot_pos, depot_info(depot, group, standing))

    state = pulse_improvement(state, depot_pos, improvement, effect)

    # The builder's hub mission, and civil service tasks at this depot.
    hub_missions =
      for {row, _} <- PlayerPaths.open_missions(info, [Settler.hub_type()]),
          row.objectId == group.pathSettlerHubId,
          do: row.id

    state =
      Enum.reduce(hub_missions, state, fn mission, state ->
        effect.(state, {:path_mission, guid, mission, {:add, Settler.contribution(group, tier)}})
      end)

    Enum.reduce(PlayerPaths.open_missions(info, [Settler.mayor_type()]), state, fn {row, _},
                                                                                   state ->
      Enum.reduce(Settler.mayor_bits(row, depot_pos), state, fn bit, state ->
        effect.(state, {:path_mission, guid, row.id, {:bit, bit}})
      end)
    end)
  end

  # Cast an improvement's spell on the players near its depot (buff stations).
  defp pulse_improvement(state, position, improvement, effect) do
    case Map.get(improvement, :spell4IdDisplay, 0) do
      0 ->
        state

      spell ->
        for(
          {g, _} <- state.player_info,
          %Entity{position: p, health: hp} <- [state.entities[g]],
          hp > 0,
          distance(p, position) <= Settler.buff_range(),
          do: g
        )
        |> Enum.reduce(state, fn g, state ->
          effect.(
            state,
            {:player_cast, g, %{spell4_id: spell, target_id: g, user_initiated: false}}
          )
        end)
    end
  end

  defp depot_info(depot, group, standing) do
    %W.ServerPathSettlerAddImprovementInfoToUnit{
      unit_id: depot,
      path_settler_improvement_group_id: group.id,
      remaining_time: max(standing.expires_at - now(), 0),
      owners: Enum.map(standing.owners, &%{owner: &1}),
      improvements: [%{name: text(group.localizedTextIdName), tier: standing.tier}]
    }
  end

  defp status(group, standing) do
    %{
      path_settler_improvement_group_id: group.id,
      tier: standing.tier,
      remaining_time_ms: max(standing.expires_at - now(), 0),
      bundle_count: standing.bundles
    }
  end

  defp broadcast_status(state, group, standing) do
    packet =
      struct(
        W.ServerPathSettlerBuildStatus,
        Map.put(status(group, standing), :path_settler_hub_id, group.pathSettlerHubId)
      )

    for {_g, %{path: %{active: 1}} = info} <- state.player_info, do: send_to(info, packet)
  end

  # A Settler entering: the standing improvements of its episode's hubs.
  defp send_build_statuses(state, guid, episode, info) do
    h = hooks(state)

    for row <- PathData.episode_missions(episode, Map.get(info.character, :faction_id)),
        row.pathMissionTypeEnum == Settler.hub_type() do
      statuses =
        for g <- PathData.improvement_groups(row.objectId),
            standing = h.settler.improvements[g.id],
            standing.expires_at > now(),
            do: status(g, standing)

      if statuses != [],
        do:
          send_to(state.player_info[guid], %W.ServerPathSettlerBuildStatusList{
            path_settler_hub_id: row.objectId,
            statuses: statuses
          })
    end

    :ok
  end

  # -- Settler projects (Infrastructure) -------------------------------------------------

  defp spawn_project_nodes(state, row, effect) do
    case Settler.project(row) do
      %{resources: resources, depot: depot} ->
        depots = depot_positions(state)

        case Map.get(depots, depot, []) do
          [{x, y, z} | _] ->
            places =
              for {i, creature, _spell, _max} <- resources, k <- 0..5 do
                angle = 2 * :math.pi() * (k + i * 0.5) / 6
                {creature, {i, {x + 30 * :math.cos(angle), y, z + 30 * :math.sin(angle)}}}
              end

            Enum.reduce(places, state, fn {creature, {i, place}}, state ->
              case spawn(state, creature, place, effect) do
                {state, nil} ->
                  state

                {state, g} ->
                  h = hooks(state)

                  put(state, %{
                    h
                    | settler: %{
                        h.settler
                        | project_nodes: Map.put(h.settler.project_nodes, g, {row.id, i})
                      }
                  })
              end
            end)

          [] ->
            state
        end

      nil ->
        state
    end
  end

  defp project_unit(state, guid, info, unit_id, creature_id, effect) do
    h = hooks(state)

    cond do
      match?({_, _}, h.settler.project_nodes[unit_id]) ->
        {mission, index} = h.settler.project_nodes[unit_id]
        row = PathData.mission(mission)

        with %{resources: resources} <- Settler.project(row),
             {_, _, spell, max} <- Enum.find(resources, fn {i, _, _, _} -> i == index end) do
          stacks = get_in(h.stacks, [guid, mission]) || %{}
          stacks = Map.update(stacks, index, 1, &min(&1 + 1, max))

          state =
            put(state, %{
              h
              | stacks:
                  Map.update(h.stacks, guid, %{mission => stacks}, &Map.put(&1, mission, stacks))
            })

          if spell > 0,
            do:
              effect.(
                state,
                {:player_cast, guid, %{spell4_id: spell, target_id: guid, user_initiated: false}}
              ),
            else: state
        else
          _ -> state
        end

      true ->
        Enum.reduce(
          PlayerPaths.open_missions(info, [Settler.infrastructure_type()]),
          state,
          fn {row, _}, state ->
            case Settler.project(row) do
              %{depot: ^creature_id, count: count} -> turn_in(state, guid, row, count, effect)
              _ -> state
            end
          end
        )
    end
  end

  defp turn_in(state, guid, row, count, effect) do
    h = hooks(state)
    stacks = get_in(h.stacks, [guid, row.id]) || %{}
    delivered = stacks |> Map.values() |> Enum.sum()

    if delivered == 0 do
      state
    else
      done = min(Map.get(h.settler.projects, row.id, 0) + delivered, count)

      state =
        put(state, %{
          h
          | stacks: Map.update(h.stacks, guid, %{}, &Map.delete(&1, row.id)),
            settler: %{h.settler | projects: Map.put(h.settler.projects, row.id, done)}
        })

      percent = done / count

      packet = %W.ServerPathSettlerInfrastructureUpdated{
        path_mission_id: row.id,
        state: if(done >= count, do: 2, else: 1),
        percent_complete: percent
      }

      for {_g, %{path: %{active: 1}} = i} <- state.player_info, do: send_to(i, packet)

      Logger.info(
        "[Path] #{guid} delivered #{delivered} to project #{row.id} (#{round(percent * 100)}%)"
      )

      effect.(state, {:path_mission, guid, row.id, {:add, delivered}})
    end
  end

  # -- Scientist --------------------------------------------------------------------------

  @doc "ClientPathScientistRequestScanbot: summon the scanbot (a passive pet that follows)."
  def request_scanbot(state, guid, profile_id) do
    with %{path: %{active: 2}} = info <- state.player_info[guid],
         nil <- Pets.pet_of(state, guid, @scanbot_spell) do
      profile = Scientist.profile(profile_id)

      state =
        Pets.summon(state, guid, %{
          effect: %{dataBits00: profile.creature2Id, durationTime: 0, passive: true},
          spell4_id: @scanbot_spell
        })

      case Pets.pet_of(state, guid, @scanbot_spell) do
        nil ->
          state

        bot ->
          h = hooks(state)

          send_to(info, %W.ServerPathScientistScanbotState{
            scanbot_unit_id: bot,
            scanbot_cooldown_ms: 0
          })

          :telemetry.execute([:bezgelor, :path, :scientist, :scanbot], %{count: 1}, %{})

          state =
            put(state, %{
              h
              | scanbots:
                  Map.put(h.scanbots, guid, %{
                    unit: bot,
                    profile: profile,
                    scan: nil,
                    ready_at: nil
                  })
            })

          mark_scannables(state, guid)
      end
    else
      # The path action with the scanbot out dismisses it (live: the same key toggles it).
      _ -> state
    end
  end

  @doc "ClientPathScientistDismissScanbot(PathAction): the scanbot goes."
  def dismiss_scanbot(state, guid) do
    h = hooks(state)
    state = put(state, %{h | scanbots: Map.delete(h.scanbots, guid)})

    case state.player_info[guid] do
      %{} = info ->
        send_to(info, %W.ServerPathScientistScanbotState{
          scanbot_unit_id: 0,
          scanbot_cooldown_ms: 0
        })

        Pets.dismiss_spell(state, guid, @scanbot_spell)

      _ ->
        state
    end
  end

  @doc """
  ClientPathScientistDismissScanbotPathAction (0x015F): the Scan button or key, which the client
  sends only while the scanbot is out (its path action sends the summon, 0x0180, otherwise). The
  bot starts scanning the player's target now instead of at its next tick (the same conditions as
  the tick's: in range, not scanned before, an open scan mission wants it, no scan running and
  the cooldown over). The bot stays; with none out, nothing happens.
  """
  def scan_with_scanbot(state, guid) do
    case Map.get(hooks(state).scanbots, guid) do
      %{scan: nil} = bot ->
        if due?(bot.ready_at, now()), do: maybe_start_scan(state, guid, bot, now()), else: state

      _ ->
        state
    end
  end

  # Tell the scientist which nearby units its open scan missions count (scannable markers).
  defp mark_scannables(state, guid) do
    with %{} = info <- state.player_info[guid], %Entity{position: pos} <- state.entities[guid] do
      missions = PlayerPaths.open_missions(info, @scan_types)

      for {row, _} <- missions,
          info_id = Scientist.creature_info(row) || 0,
          targets = Scientist.targets(row),
          c <- Creatures.in_range(state.zone_creatures, pos, 200.0, false, now()),
          c.entity.creature_id in targets do
        send_to(info, %W.ServerPathScientistAddCreatureInfoToCreature{
          unit_id: c.entity.guid,
          path_scientist_creature_info_id: info_id
        })
      end
    end

    state
  end

  # A scanbot's tick: start a scan of the target, or finish one.
  defp scanbot_tick(state, now, effect) do
    Enum.reduce(hooks(state).scanbots, state, fn {guid, bot}, state ->
      cond do
        bot.scan && bot.scan.done_at <= now -> finish_scan(state, guid, bot, now, effect)
        bot.scan == nil and due?(bot.ready_at, now) -> maybe_start_scan(state, guid, bot, now)
        true -> state
      end
    end)
  end

  defp maybe_start_scan(state, guid, bot, now) do
    with %{target: target} = info when is_integer(target) <- state.player_info[guid],
         %Entity{position: pos} <- state.entities[guid],
         %{entity: %{creature_id: creature_id, position: tpos}} <-
           Creatures.get(state.zone_creatures, target, now),
         false <- MapSet.member?(Map.get(hooks(state).scanned, guid, MapSet.new()), target),
         true <- distance(pos, tpos) <= Scientist.seek_distance(bot.profile),
         [_ | _] <- scan_missions(info, creature_id) do
      h = hooks(state)

      scan = %{
        target: target,
        creature: creature_id,
        done_at: now + Scientist.scan_ms(bot.profile)
      }

      Logger.debug("[Path] #{guid} scanbot scanning #{target} (creature #{creature_id})")
      put(state, %{h | scanbots: Map.put(h.scanbots, guid, %{bot | scan: scan})})
    else
      _ -> state
    end
  end

  defp scan_missions(info, creature_id) do
    for {row, progress} <- PlayerPaths.open_missions(info, @scan_types),
        step = Scientist.scan_step(row, progress, creature_id),
        do: {row, step}
  end

  defp finish_scan(state, guid, bot, now, effect) do
    h = hooks(state)

    scanned =
      Map.update(h.scanned, guid, MapSet.new([bot.scan.target]), &MapSet.put(&1, bot.scan.target))

    cooldown = Scientist.cooldown_ms(bot.profile)

    state =
      put(state, %{
        h
        | scanned: scanned,
          scanbots: Map.put(h.scanbots, guid, %{bot | scan: nil, ready_at: now + cooldown})
      })

    case state.player_info[guid] do
      %{} = info ->
        send_to(info, %W.ServerPathScientistScanbotState{
          scanbot_unit_id: bot.unit,
          scanbot_cooldown_ms: cooldown
        })

        send_to(info, %W.ServerPathScientistUnitScanParameters{
          unit_id: bot.scan.target,
          scan_reward_flags: 0,
          scannable: false
        })

        Logger.info("[Path] #{guid} scanned #{bot.scan.target} (creature #{bot.scan.creature})")

        :telemetry.execute([:bezgelor, :path, :scientist, :scan], %{count: 1}, %{
          creature_id: bot.scan.creature
        })

        Enum.reduce(scan_missions(info, bot.scan.creature), state, fn {row, step}, state ->
          state = effect.(state, {:path_mission, guid, row.id, step})

          case Scientist.scan_buff(row) do
            nil ->
              state

            spell ->
              effect.(
                state,
                {:player_cast, guid, %{spell4_id: spell, target_id: guid, user_initiated: false}}
              )
          end
        end)

      _ ->
        state
    end
  end

  defp datacube(state, guid, info, creature_id, effect) do
    case PathData.datacube_for_creature(creature_id) do
      nil ->
        state

      datacube ->
        h = hooks(state)
        found = Map.get(h.datacubes, guid, MapSet.new())

        state =
          Enum.reduce(
            PlayerPaths.open_missions(info, [Scientist.datacube_type()]),
            state,
            fn {row, _}, state ->
              case Scientist.datacube_step(row, creature_id, found) do
                nil -> state
                step -> effect.(state, {:path_mission, guid, row.id, step})
              end
            end
          )

        h = hooks(state)
        put(state, %{h | datacubes: Map.put(h.datacubes, guid, MapSet.put(found, datacube))})
    end
  end

  defp experiment(state, guid, info, unit_id, creature_id) do
    with experiment when is_integer(experiment) <-
           PathData.experimentation_for_creature(creature_id),
         [_ | _] <-
           for(
             {row, _} <- PlayerPaths.open_missions(info, [Scientist.experimentation_type()]),
             row.objectId == experiment,
             do: row
           ) do
      h = hooks(state)

      send_to(info, %W.ServerPathScientistExperimentationInvoke{
        unit_id: unit_id,
        current_pattern: :binary.copy(<<0>>, 16)
      })

      put(state, %{h | experiments: Map.put(h.experiments, guid, experiment)})
    else
      _ -> state
    end
  end

  @doc "ClientPathMissionAttemptScientistExperimentation: the experiment the player opened is done."
  def attempt_experiment(state, guid, effect) do
    h = hooks(state)

    with experiment when is_integer(experiment) <- Map.get(h.experiments, guid),
         %{} = info <- state.player_info[guid] do
      state = put(state, %{h | experiments: Map.delete(h.experiments, guid)})

      Enum.reduce(
        PlayerPaths.open_missions(info, [Scientist.experimentation_type()]),
        state,
        fn {row, _}, state ->
          if row.objectId == experiment,
            do: effect.(state, {:path_mission, guid, row.id, :complete}),
            else: state
        end
      )
    else
      _ -> state
    end
  end

  # -- Explorer -----------------------------------------------------------------------------

  @doc """
  ClientPathExplorerProgressReport: the player says it reached node `index` of
  `mission` (explorer areas, vistas, scout caches; cartography): checked
  against where it is.
  """
  def progress_report(state, guid, mission, index, effect) do
    with %{} = info <- state.player_info[guid],
         %Entity{position: pos} <- state.entities[guid],
         {row, progress} <-
           Enum.find(
             PlayerPaths.open_missions(
               info,
               Explorer.node_types() ++ [Explorer.explore_zone_type()]
             ),
             fn {r, _} -> r.id == mission end
           ) do
      cond do
        row.pathMissionTypeEnum == Explorer.explore_zone_type() ->
          effect.(state, {:path_mission, guid, mission, :complete})

        index in Explorer.reached(row, progress, pos) ->
          state = forget_nodes(state, guid)
          effect.(state, {:path_mission, guid, mission, {:bit, index}})

        true ->
          Logger.warning(
            "[Path] #{guid} reported node #{index} of mission #{mission} away from it; refused"
          )

          state
      end
    else
      _ ->
        Logger.warning(
          "[Path] #{guid} reported mission #{mission}, which it doesn't have open; refused"
        )

        state
    end
  end

  @doc "ClientPathExplorerPowerMapProgress: one orb of a power map."
  def power_map_progress(state, guid, mission, effect) do
    with %{} = info <- state.player_info[guid],
         true <-
           Enum.any?(PlayerPaths.open_missions(info, [Explorer.power_map_type()]), fn {r, _} ->
             r.id == mission
           end) do
      send_to(info, %W.ServerPathMissionAdvanced{path_mission_id: mission})
      effect.(state, {:path_mission, guid, mission, {:add, 1}})
    else
      _ -> state
    end
  end

  # Scavenger hunts: the start creature, then clue units (activate or kill).
  defp hunt_unit(state, guid, info, _unit_id, creature_id, how, effect) do
    hunts = PlayerPaths.open_missions(info, [Explorer.hunt_type()])

    Enum.reduce(hunts, state, fn {row, progress}, state ->
      started? = MapSet.member?(Map.get(hooks(state).hunts, guid, MapSet.new()), row.id)
      hunt = Explorer.hunt(row)

      cond do
        (not started? and how == :activate and hunt) && hunt.creature2IdStart == creature_id ->
          start_hunt(state, guid, info, row, progress)

        started? ->
          case Enum.find(Explorer.clues(row), fn {i, clue} ->
                 not Missions.bit?(progress, i) and Explorer.clue_kind(clue) == how and
                   creature_id in Explorer.clue_creatures(clue)
               end) do
            {index, clue} -> solve_clue(state, guid, info, row, index, clue, effect)
            nil -> state
          end

        true ->
          state
      end
    end)
  end

  defp start_hunt(state, guid, info, row, progress) do
    h = hooks(state)
    Logger.info("[Path] #{guid} started scavenger hunt #{row.id}")

    for {index, clue} <- Explorer.clues(row), not Missions.bit?(progress, index) do
      case Explorer.clue_kind(clue) do
        :dig ->
          send_to(info, %W.ServerPathExplorerScavengerHuntClueAddWorldLocation{
            world_location2_id: Map.get(clue, :worldLocation2IdMiniMap, 0),
            path_explorer_scavenger_clue_id: clue.id
          })

        _ ->
          creatures = Explorer.clue_creatures(clue)

          units =
            for c <- Creatures.list(state.zone_creatures),
                c.entity.creature_id in creatures,
                do: c.entity.guid

          send_to(info, %W.ServerPathExplorerScavengerHuntClueAddUnitList{
            path_explorer_scavenger_clue_id: clue.id,
            unit_ids: Enum.take(units, 64)
          })
      end
    end

    put(state, %{
      h
      | hunts: Map.update(h.hunts, guid, MapSet.new([row.id]), &MapSet.put(&1, row.id))
    })
  end

  defp solve_clue(state, guid, info, row, index, clue, effect) do
    Logger.info("[Path] #{guid} solved clue #{index} of scavenger hunt #{row.id}")

    send_to(info, %W.ServerPathExplorerScavengerHuntClueRemoveByClueId{
      path_explorer_scavenger_clue_id: clue.id
    })

    effect.(state, {:path_mission, guid, row.id, {:bit, index}})
  end

  @doc "ClientCastPathExplorerSearching: digging for a clue where the player stands."
  def search(state, guid, clue_id, effect) do
    with %{} = info <- state.player_info[guid],
         %Entity{position: pos} <- state.entities[guid] do
      Enum.reduce(PlayerPaths.open_missions(info, [Explorer.hunt_type()]), state, fn {row,
                                                                                      progress},
                                                                                     state ->
        case Enum.find(Explorer.clues(row), fn {i, clue} ->
               not Missions.bit?(progress, i) and Explorer.clue_kind(clue) == :dig and
                 clue_id in [0, clue.id] and
                 match?(%{}, Explorer.dig_site(clue)) and
                 Explorer.at_dig?(Explorer.dig_site(clue), pos)
             end) do
          {index, clue} -> solve_clue(state, guid, info, row, index, clue, effect)
          nil -> state
        end
      end)
    else
      _ -> state
    end
  end

  defp door(state, guid, info, creature_id, effect) do
    Enum.reduce(PlayerPaths.open_missions(info, [Explorer.door_type()]), state, fn {row, _},
                                                                                   state ->
      if creature_id in Explorer.door_creatures(row),
        do: effect.(state, {:path_mission, guid, row.id, :complete}),
        else: state
    end)
  end

  @doc """
  A path mission request from the player's client or a GM command
  (`BezgelorWorld.Zone.Instance.path_mission/3`): `{:progress_report, mission,
  index}`, `{:power_map_progress, mission}`, `{:search, clue_id}`,
  `{:request_scanbot, profile}`, `:dismiss_scanbot`, `:scan_with_scanbot`, `:attempt_experiment`,
  `{:build_tier, group, tier}`, `{:start_holdout, mission}`, `{:cancel_holdout, mission}`.
  """
  def client(state, guid, request, effect) do
    case request do
      {:progress_report, mission, index} ->
        progress_report(state, guid, mission, index, effect)

      {:power_map_progress, mission} ->
        power_map_progress(state, guid, mission, effect)

      {:search, clue_id} ->
        search(state, guid, clue_id, effect)

      {:request_scanbot, profile} ->
        toggle_scanbot(state, guid, profile)

      :dismiss_scanbot ->
        dismiss_scanbot(state, guid)

      :scan_with_scanbot ->
        scan_with_scanbot(state, guid)

      :attempt_experiment ->
        attempt_experiment(state, guid, effect)

      {:build_tier, group, tier} ->
        build(state, guid, group, tier, effect)

      {:start_holdout, mission} ->
        start_holdout(state, guid, mission, nil, effect)

      {:cancel_holdout, mission} ->
        ScriptHooks.signal(state, {:path_holdout, mission}, :cancel, nil, effect)

      other ->
        Logger.warning("[Path] Unknown path mission request #{inspect(other)}")
        state
    end
  end

  # The scanbot key toggles it.
  defp toggle_scanbot(state, guid, profile) do
    if Map.has_key?(hooks(state).scanbots, guid),
      do: dismiss_scanbot(state, guid),
      else: request_scanbot(state, guid, profile)
  end

  # ---------------------------------------------------------------------------
  # The tick (every creature tick; works once a second)

  @doc "Scanbot scans, improvement expiry and buff pulses, resource node respawns."
  def tick(state, now, effect) do
    h = hooks(state)

    if not due?(h.next_tick, now) do
      state
    else
      state = put(state, %{h | next_tick: now + @tick_ms})

      state
      |> scanbot_tick(now, effect)
      |> settler_tick(now, effect)
    end
  end

  defp settler_tick(state, now, effect) do
    h = hooks(state)
    s = h.settler

    {due, waiting} = Enum.split_with(s.respawns, fn {at, _} -> at <= now end)
    state = put(state, %{h | settler: %{s | respawns: waiting}})

    state =
      Enum.reduce(due, state, fn {_, node}, state ->
        spawn_resource_node(state, node.creature, node.item, node.place, effect)
      end)

    h = hooks(state)

    {standing, expired} =
      Enum.split_with(h.settler.improvements, fn {_id, imp} -> imp.expires_at > now end)

    for {id, _} <- expired, do: Logger.info("[Path] Settler improvement #{id} expired")
    state = put(state, %{h | settler: %{h.settler | improvements: Map.new(standing)}})

    if due?(h.settler.next_pulse, now) and standing != [] do
      h = hooks(state)
      state = put(state, %{h | settler: %{h.settler | next_pulse: now + Settler.buff_pulse_ms()}})
      depots = depot_positions(state)

      Enum.reduce(standing, state, fn {id, imp}, state ->
        with %{} = group <- PathData.row(:improvement_group, id),
             %{} = improvement <- Settler.tier(group, imp.tier),
             [pos | _] <- Map.get(depots, group.creature2IdDepot, []) do
          pulse_improvement(state, pos, improvement, effect)
        else
          _ -> state
        end
      end)
    else
      state
    end
  end

  # ---------------------------------------------------------------------------
  # Portal / GM view

  @doc "Zone-wide path state for the portal: standing improvements, projects, running holdouts."
  def summary(state) do
    h = hooks(state)
    now = now()

    %{
      improvements:
        for(
          {id, imp} <- h.settler.improvements,
          do: %{
            group_id: id,
            tier: imp.tier,
            bundles: imp.bundles,
            owners: imp.owners,
            remaining_ms: max(imp.expires_at - now, 0)
          }
        ),
      projects: h.settler.projects,
      resource_nodes: map_size(h.settler.resource_nodes),
      scanbots: map_size(h.scanbots),
      holdouts:
        for(
          %{key: {:path_holdout, m}} <- ScriptHooks.scripts(state).instances |> Map.values(),
          do: m
        )
    }
  end

  # ---------------------------------------------------------------------------

  defp spawn(state, creature_id, {x, y, z}, effect) do
    case Creatures.spawn_dynamic(state.zone_creatures, %{
           creature_id: creature_id,
           position: [x, y, z],
           rotation: {0.0, 0.0, 0.0}
         }) do
      {{:ok, guid}, cs} ->
        state = effect.(%{state | zone_creatures: cs}, {:introduce_creature, guid})
        {state, guid}

      {{:error, reason}, _} ->
        Logger.warning("[Path] Spawn of #{creature_id} failed: #{inspect(reason)}")
        {state, nil}
    end
  end

  defp despawn(state, guid),
    do: %{
      state
      | zone_creatures: Creatures.remove(state.zone_creatures, guid),
        creature_casters: Map.delete(state.creature_casters, guid)
    }

  defp send_to(%{connection: connection}, %module{} = packet) when is_pid(connection) do
    {:ok, writer} = module.write(packet, PacketWriter.new())
    Connection.send_packet(connection, module.opcode(), PacketWriter.to_binary(writer))
  end

  defp send_to(_info, _packet), do: :ok

  defp deliver(%{connection: connection}, packets) when is_pid(connection) do
    for %module{} = p <- packets do
      {:ok, writer} = module.write(p, PacketWriter.new())
      Connection.send_packet(connection, module.opcode(), PacketWriter.to_binary(writer))
    end
  end

  defp deliver(_info, _packets), do: :ok

  defp broadcast_near(state, position, packet) do
    for {g, info} <- state.player_info,
        %Entity{position: p} <- [state.entities[g]],
        distance(p, position) <= 200.0,
        do: send_to(info, packet)

    :ok
  end

  defp text(id) do
    case BezgelorData.get_text(id) do
      {:ok, t} -> t
      :error -> ""
    end
  rescue
    _ -> ""
  end

  defp distance({x1, y1, z1}, {x2, y2, z2}),
    do: :math.sqrt((x1 - x2) * (x1 - x2) + (y1 - y2) * (y1 - y2) + (z1 - z2) * (z1 - z2))

  defp now, do: System.monotonic_time(:millisecond)

  # Is a time (monotonic ms, possibly negative; nil: never set) due?
  defp due?(nil, _now), do: true
  defp due?(at, now), do: at <= now
end
