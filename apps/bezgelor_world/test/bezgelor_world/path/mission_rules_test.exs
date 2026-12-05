defmodule BezgelorWorld.Path.MissionRulesTest do
  @moduledoc """
  The path mission rules (pure, real client tables): how each type is counted
  and how many it needs, and the per-path rules - holdout waves, explorer
  nodes and cartography, scientist scans and datacubes, settler costs,
  bundles, contribution, civil service and public safety.
  """
  use ExUnit.Case, async: true

  import Bitwise

  alias BezgelorData.Paths, as: PathData
  alias BezgelorWorld.Path.{Explorer, Holdout, Missions, Scientist, Settler}

  defp row(id), do: PathData.mission(id)

  describe "style and needed (client GetNumCompleted / GetNumNeeded)" do
    test "each starter type" do
      cases = [
        # {mission, style, needed}
        {156, :flag, 1},
        {35, :bits, 1},
        {819, :bits, 16},
        {1254, :flag, 1},
        {700, :bits, 3},
        {1977, :count, 4},
        {694, :flag, 1},
        {160, :count, 100},
        {1365, :bits, 6},
        {2136, :count, 15},
        {2138, :bits, 3},
        {3106, :flag, 1},
        {650, :count, 4},
        {191, :count, 85},
        {1980, :count, 10},
        {2121, :bits, 6},
        {2120, :bits, 1},
        {2123, :bits, 3},
        {716, :count, 5}
      ]

      for {id, style, needed} <- cases do
        assert {id, Missions.style(row(id)), Missions.needed_for(row(id))} == {id, style, needed}
      end
    end

    test "advance: counts cap at needed, bits past needed are ignored, flags complete" do
      hub = row(650)
      p = Missions.new(hub)
      p = Missions.advance(p, hub, {:add, 3})
      assert %{objective_flags: 3, completed: false} = p
      assert %{objective_flags: 4, completed: true} = Missions.advance(p, hub, {:add, 3})

      cache = row(2123)
      p = Missions.new(cache)
      p = Missions.advance(p, cache, {:bit, 2})
      p = Missions.advance(p, cache, {:bit, 7})
      assert p.objective_flags == 0b100 and not p.completed

      p =
        cache
        |> then(&Missions.advance(p, &1, {:bit, 0}))
        |> then(&Missions.advance(&1, cache, {:bit, 1}))

      assert p.completed

      holdout = row(156)
      assert %{completed: true} = Missions.advance(Missions.new(holdout), holdout, :complete)
      done = Missions.advance(Missions.new(holdout), holdout, :complete)
      assert Missions.advance(done, holdout, {:add, 1}) == done
    end

    test "GM complete fills what the client counts" do
      assert %{objective_flags: 0b111, completed: true} =
               Missions.complete(Missions.new(row(2123)), row(2123))

      assert %{objective_flags: 100, completed: true} =
               Missions.complete(Missions.new(row(160)), row(160))
    end
  end

  describe "Soldier holdouts" do
    test "the Northern Wilds holdouts have beacons and waves; the last has the boss" do
      plan = PathData.holdout(156)
      assert plan.event == 2 and plan.type == 0
      assert PathData.holdout_for_beacon(hd(plan.beacons)) == 156
      assert Holdout.wave_count(plan) == 4
      assert Holdout.boss_wave?(plan, 3) and not Holdout.boss_wave?(plan, 0)
      assert 15_614 in Holdout.wave_creatures(plan, 3)
      assert length(Holdout.wave_creatures(plan, 0)) == 3

      assert Holdout.timed?(PathData.holdout(34))
      assert Holdout.defend?(PathData.holdout(33))
    end

    test "waves appear on a ring around the holdout" do
      for {x, _y, z} <- Holdout.positions({100.0, 5.0, 100.0}, 1, 4) do
        assert_in_delta :math.sqrt((x - 100) * (x - 100) + (z - 100) * (z - 100)), 20.0, 0.01
      end
    end

    test "every starter holdout has a plan" do
      for episode <- [8, 226, 40, 256, 13, 253, 233, 15],
          m <-
            PathData.episode_missions(episode, nil) ++
              PathData.episode_missions(episode, 167) ++ PathData.episode_missions(episode, 166),
          m.pathMissionTypeEnum == 0,
          uniq: true do
        plan = PathData.holdout(m.id)
        assert plan, "holdout #{m.id} has no plan"
        assert Holdout.wave_count(plan) > 0
      end
    end
  end

  describe "Soldier beacons and SWAT tools" do
    test "every non-holdout Soldier mission's beacon leads to it; SWAT 3181 has the EMP-athizer" do
      assert PathData.soldier_mission_for_beacon(53_559) == 3181
      assert %{type: 7, beacons: [53_559], spell: 58_012} = PathData.soldier_mission(3181)
      # A holdout beacon is not a "soldier mission" beacon (Scripts.PathHoldout has those).
      assert PathData.soldier_mission_for_beacon(12_508) == nil
      # Assassinate / Demolition / Rescue have beacons too.
      assert PathData.soldier_mission_for_beacon(18_988) == 669
    end

    test "start sets the started flag only; only SWAT missions have a tool" do
      progress = Missions.new(row(3181))
      refute Missions.started?(progress)
      started = Missions.advance(progress, row(3181), :start)
      assert Missions.started?(started)
      assert %{objective_flags: 0, completed: false} = started
      assert Missions.tool_spell(row(3181)) == 58_012
      assert Missions.tool_spell(row(716)) == 28_097
      # Demolition 665's tagged spell is the explosion, not a tool
      assert Missions.tool_spell(row(665)) == nil
    end

    test "a beacon mission waits for its beacon; holdouts and other paths don't" do
      progress = Missions.new(row(3181))
      assert Missions.awaits_beacon?(row(3181), progress)
      refute Missions.awaits_beacon?(row(3181), Missions.advance(progress, row(3181), :start))
      refute Missions.awaits_beacon?(row(156), Missions.new(row(156)))
      refute Missions.awaits_beacon?(row(35), Missions.new(row(35)))
    end
  end

  describe "Explorer" do
    test "a vista's node, reached within its radius" do
      vista = row(35)
      assert [{0, %{position: {x, y, z}, radius: r}}] = Explorer.nodes(vista)
      assert Explorer.reached(vista, Missions.new(vista), {x + r + 5, y, z}) == [0]
      assert Explorer.reached(vista, Missions.new(vista), {x + r + 40, y, z}) == []
      done = %{Missions.new(vista) | objective_flags: 1}
      assert Explorer.reached(vista, done, {x, y, z}) == []
    end

    test "cartography completes after three quarters of the subzones" do
      carto = row(1254)
      subzones = Explorer.subzones(carto)
      assert length(subzones) >= 4

      {p, steps} =
        Enum.reduce(subzones, {Missions.new(carto), []}, fn zone, {p, steps} ->
          case Explorer.explore_step(carto, p, zone) do
            {:flags, f} -> {%{p | objective_flags: f}, [:flags | steps]}
            :complete -> {p, [:complete | steps]}
            nil -> {p, steps}
          end
        end)

      assert :complete in steps
      assert p.objective_flags > 0
    end

    test "scavenger hunt clues and kinds" do
      hunt = row(700)
      clues = Explorer.clues(hunt)
      assert length(clues) == 3

      assert Enum.all?(clues, fn {_, clue} ->
               Explorer.clue_kind(clue) in [:activate, :kill, :dig]
             end)
    end
  end

  describe "Scientist" do
    test "a scan is worth 20%, checklist kinds a bit each" do
      scan = row(160)
      assert Scientist.scan_step(scan, Missions.new(scan), 15_888) == {:add, 20}
      assert Scientist.scan_step(scan, Missions.new(scan), 1) == nil
      assert Scientist.scan_buff(scan) == 26_247

      checklist = row(1365)
      [target | _] = Scientist.targets(checklist)
      p = %{Missions.new(checklist) | objective_flags: 0b1}
      assert Scientist.scan_step(checklist, p, target) == {:bit, 1}
    end

    test "datacube discovery counts the zone's datacubes held by creatures" do
      cubes = Scientist.zone_datacubes(6)
      assert length(cubes) == 15
      {creature, cube} = Enum.find(PathData.datacube_creatures(), fn {_c, d} -> d in cubes end)
      assert Scientist.datacube_step(row(2136), creature, MapSet.new()) == {:add, 1}
      assert Scientist.datacube_step(row(2136), creature, MapSet.new([cube])) == nil
    end
  end

  describe "Settler" do
    test "Northern Wilds hub: costs in Salvaged Machine Parts, one bundle, more bundles" do
      group = PathData.row(:improvement_group, 11)
      hub = PathData.row(:settler_hub, 46)
      improvement = Settler.tier(group, 0)
      assert Settler.costs(hub, improvement) == [{14_400, 5}]
      assert Settler.contribution(group, 0) == 1
      assert PathData.resource_node(14_400) == 25_492

      first = Settler.built(nil, group, 0, 1_000, "Tester")
      assert %{bundles: 1, expires_at: 301_000, owners: ["Tester"]} = first
      second = Settler.built(first, group, 0, 2_000, "Other")
      assert second.bundles == 2 and second.expires_at == 601_000
      assert second.owners == ["Other", "Tester"]
      assert Settler.tier(group, 3) == nil
    end

    test "civil service tasks at a depot, public safety quests" do
      mayor = row(2121)

      [{x, y, z} | _] =
        for t <- [17_638],
            {:ok, wl} <- [BezgelorData.Store.get(:world_locations, t)],
            do: {wl.position0, wl.position1, wl.position2}

      assert 0 in Settler.mayor_bits(mayor, {x, y, z})
      assert Settler.mayor_bits(mayor, {x + 100, y, z}) == []

      assert Settler.sheriff_bit(row(2120), 3889) == 0
      assert Settler.sheriff_bit(row(2120), 1) == nil
    end

    test "a hub spawns nodes for every resource item with a known resource creature" do
      hub = PathData.row(:settler_hub, 21)
      assert Settler.resource_items(hub) == [14_404, 14_403]
      assert Settler.node_items(hub) == [14_404, 14_403]
      assert is_integer(PathData.resource_node(14_404))
      assert is_integer(PathData.resource_node(14_403))
    end

    test "a hub without resource places rings its depots" do
      hub = PathData.row(:settler_hub, 116)
      places = Settler.node_places(hub, %{26_351 => [{0.0, 0.0, 0.0}]})
      assert length(places) == 6
      assert Enum.all?(places, fn {x, _, z} -> abs(:math.sqrt(x * x + z * z) - 35.0) < 0.01 end)
    end

    test "ring nodes stand on the terrain, not at the depot's height" do
      hub = PathData.row(:settler_hub, 116)
      depot = {0.0, -977.0, 0.0}
      # a slope: the ground rises 4 m east of the depot
      slope = fn x, _z -> -977.0 + x / 35.0 * 4.0 end
      places = Settler.node_places(hub, %{26_351 => [depot]}, slope)
      assert length(places) == 6
      assert Enum.all?(places, fn {x, y, _z} -> abs(y - slope.(x, 0)) < 1.0e-9 end)
      assert Enum.any?(places, fn {_x, y, _z} -> abs(y - -977.0) > 3.0 end)
    end

    test "a ring keeps the depot's height where the terrain is missing or far from it (a depot inside a structure)" do
      hub = PathData.row(:settler_hub, 128)
      depot = {0.0, -1326.0, 0.0}

      for height_fun <- [fn _, _ -> nil end, fn _, _ -> -1067.8 end] do
        places = Settler.node_places(hub, %{26_502 => [depot]}, height_fun)
        assert length(places) == 6
        assert Enum.all?(places, fn {_x, y, _z} -> y == -1326.0 end)
      end
    end

    test "a project's resources and depot" do
      assert %{depot: 35_818, count: 30, resources: [{0, 35_819, 39_524, 1}]} =
               Settler.project(row(1980))
    end
  end

  test "bits helper" do
    assert Missions.bit?(%{objective_flags: bsl(1, 3)}, 3)
    refute Missions.bit?(%{objective_flags: 0}, 0)
  end
end
