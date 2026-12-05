defmodule BezgelorWorld.Tradeskills.ZoneHarvestTest do
  @moduledoc """
  Gathering through a real zone instance and the database: the tradeskill
  prerequisite, the node going away for its viewers, the yield as loot
  pinatas, the pickup into the supply satchel, the XP, the respawn, and the
  Fallen Tree of "A Fiery Escape" (#91) that needs no tradeskill.
  """
  use ExUnit.Case, async: false

  import BezgelorWorld.MailFixtures, only: [player: 2]

  alias BezgelorCore.{Entity, EntityId}
  alias BezgelorProtocol.ClientOracle
  alias BezgelorWorld.{CreatureManager, Inventory, SupplySatchel, Tradeskills}
  alias BezgelorWorld.Zone.{Instance, InstanceSupervisor}

  @moduletag :database

  @position {3606.116, -844.536, -2145.469}
  @iron_node 18_563
  @fallen_tree 30_796

  setup do
    BezgelorDb.DataCase.checkout_sandbox(%{async: false})
    world_id = 970_000 + System.unique_integer([:positive])
    {:ok, pid} = InstanceSupervisor.start_instance(world_id, 1, %{id: world_id, name: "HarvestTest"})
    on_exit(fn -> InstanceSupervisor.stop_instance(world_id, 1) end)
    {:ok, zone: {world_id, 1}, world_id: world_id, pid: pid}
  end

  defp node(world_id, creature_id) do
    {:ok, guid} = CreatureManager.spawn_creature(1, @position, world_id)
    {x, y, z} = @position
    spawn_def = %{entity_type: 5, creature_id: creature_id, position: [x, y, z], display_info: 27_356}

    :ok =
      Instance.update_creature({world_id, 1}, guid, fn c ->
        %{c | entity: %{c.entity | creature_id: creature_id, name: "Node"}} |> Map.put(:spawn_def, spawn_def)
      end)

    {guid, spawn_def}
  end

  defp connection(tag) do
    test = self()

    spawn_link(fn ->
      loop = fn loop ->
        receive do
          {:"$gen_cast", {:send_packet, opcode, data}} -> send(test, {:sent, tag, opcode, data})
        end

        loop.(loop)
      end

      loop.(loop)
    end)
  end

  defp join(zone, p, tag) do
    c = p.character
    conn = connection(tag)

    entity = %Entity{
      guid: EntityId.player(c.id),
      type: :player,
      name: c.name,
      level: 10,
      position: @position,
      rotation: {0.0, 0.0, 0.0},
      health: 600,
      max_health: 600
    }

    # The real character is an Ecto struct (no Access): a zone that indexes into it crashes (found by the day-one run).
    character = %{
      c
      | race: 1, level: 10, total_xp: 0, faction_id: 167, active_path: 0, world_id: elem(zone, 0), world_zone_id: 0, title: 0
    }

    :ok = Instance.enter(zone, entity, character, conn)
    %{guid: entity.guid, cid: c.id, conn: conn, tag: tag, name: c.name, character: character}
  end

  defp packet(tag, opcode, timeout \\ 5_000) do
    assert_receive {:sent, ^tag, ^opcode, data}, timeout
    if ClientOracle.available?(), do: assert(:ok = ClientOracle.accepts?(opcode, data))
    data
  end

  defp sync(pid), do: Instance.loot_list(pid)

  # A gathering tool in the Tool slot (EquippedItem 6): 12631 Novice's Laser Pickaxe, 19026 Expert's.
  defp equip_tool(cid, item_id) do
    {:ok, model} = cid |> Inventory.load() |> Inventory.create(item_id, 1, :admin)
    {:ok, _} = Inventory.commit(model)
    item = cid |> BezgelorDb.Inventory.get_items() |> Enum.find(&(&1.item_id == item_id))
    {:ok, _} = BezgelorDb.Inventory.move_item(item, :equipped, 0, 6)
  end

  # Equip the Novice tool that learning the tradeskill granted (as a player would from the bags).
  defp equip_granted(cid, item_id) do
    item = cid |> BezgelorDb.Inventory.get_items(:bag) |> Enum.find(&(&1.item_id == item_id))
    assert item, "learning the tradeskill should have granted item #{item_id}"
    {:ok, _} = BezgelorDb.Inventory.move_item(item, :equipped, 0, 6)
  end

  test "without Mining the iron node stays; with it, it is gathered into pinatas, the satchel and XP", ctx do
    p = player("Miner", level: 10)
    a = join(ctx.zone, p, :a)
    {guid, spawn_def} = node(ctx.world_id, @iron_node)

    Instance.activate_unit(ctx.zone, a.guid, guid, :plain)
    sync(ctx.pid)
    assert Instance.get_creature(ctx.zone, guid) != nil
    assert Instance.loot_list(ctx.pid).drops == []

    {:ok, _} = Tradeskills.learn(%{id: a.cid, name: a.name}, 13, 0)

    # Mining is not enough: the node needs a Laser Pickaxe in the tool slot (the player is told)
    Instance.activate_unit(ctx.zone, a.guid, guid, :plain)
    sync(ctx.pid)
    assert Instance.get_creature(ctx.zone, guid) != nil
    assert_receive {:sent, :a, :server_chat, _}, 2_000

    equip_granted(a.cid, 12_631)
    Instance.activate_unit(ctx.zone, a.guid, guid, :plain)
    sync(ctx.pid)

    assert Instance.get_creature(ctx.zone, guid) == nil
    [primary | _] = drops = Instance.loot_list(ctx.pid).drops
    assert Enum.all?(drops, &(&1.members == [a.guid] and &1.drop.source == :harvest))
    assert Enum.any?(drops, &(&1.drop.item_id == 81_821))
    packet(:a, :server_profession_update)
    assert %{xp: 60} = Enum.find(Tradeskills.list(a.cid), &(&1.tradeskill_id == 13))

    # Picking up the iron puts it in the satchel
    iron = Enum.find(drops, &(&1.drop.item_id == 81_821)) || primary
    Instance.loot(ctx.zone, a.guid, {:loot_item, iron.id})
    sync(ctx.pid)
    packet(:a, :server_supply_satchel_update)
    assert SupplySatchel.count(SupplySatchel.load(a.cid), 81_821) == iron.drop.count

    # The respawn timer brings it back
    send(ctx.pid, {:harvest_respawn, spawn_def})
    sync(ctx.pid)
    assert Instance.creatures_in_range(ctx.zone, @position, 5.0) |> Enum.any?(&(&1.entity.creature_id == @iron_node))
  end

  test "a Fallen Tree needs no tradeskill and gives no loot", ctx do
    p = player("Lumber", level: 6)
    a = join(ctx.zone, p, :a)
    {guid, _} = node(ctx.world_id, @fallen_tree)
    Instance.activate_unit(ctx.zone, a.guid, guid, :plain)
    sync(ctx.pid)
    assert Instance.get_creature(ctx.zone, guid) == nil
    assert Instance.loot_list(ctx.pid).drops == []
  end

  describe "group harvest rules" do
    alias BezgelorWorld.Group.Manager, as: Groups

    defp group_up(a, b, rules) do
      for m <- [a, b] do
        Groups.player_online(m.cid, %{
          name: m.name, faction: 167, race: 1, class: 1, sex: 0, level: 10, path: 0,
          guid: m.guid, connection: m.conn, world_id: 0, world_zone_id: 0, instance_id: 1,
          position: @position, health: 600, health_max: 600
        })
      end

      Groups.request(:invite, [a.cid, b.name, System.monotonic_time(:millisecond)])
      Groups.sync()
      Groups.request(:invite_response, [b.cid, Groups.group_id(a.cid), true])
      Groups.sync()
      group_id = Groups.group_id(a.cid)
      assert group_id != nil
      Groups.request(:set_loot_rules, [a.cid, group_id, rules])
      Groups.sync()

      on_exit(fn ->
        Groups.request(:leave, [a.cid, group_id, true])
        Groups.sync()
        for m <- [a, b], do: Groups.player_offline(m.cid)
      end)

      group_id
    end

    defp gather_three(ctx, a) do
      for _ <- 1..3 do
        {guid, _} = node(ctx.world_id, @iron_node)
        Instance.activate_unit(ctx.zone, a.guid, guid, :plain)
        sync(ctx.pid)
      end

      Instance.loot_list(ctx.pid).drops
    end

    test "FirstTagger (the default): the harvester alone takes the yield", ctx do
      a = join(ctx.zone, player("Tagger", level: 10), :a)
      b = join(ctx.zone, player("Partner", level: 10), :b)
      {:ok, _} = Tradeskills.learn(%{id: a.cid, name: a.name}, 13, 0)
      equip_tool(a.cid, 12_631)
      group_up(a, b, %{loot_rule: 0, loot_rule_threshold: 0, loot_threshold: 3, harvest_rule: 1})

      drops = gather_three(ctx, a)
      assert length(drops) >= 3
      assert Enum.all?(drops, &(&1.members == [a.guid] and &1.can_loot == MapSet.new([a.guid])))
    end

    test "RoundRobin: the group's members near the node take the drops in turn", ctx do
      a = join(ctx.zone, player("Rotator", level: 10), :a)
      b = join(ctx.zone, player("Partner", level: 10), :b)
      {:ok, _} = Tradeskills.learn(%{id: a.cid, name: a.name}, 13, 0)
      equip_tool(a.cid, 12_631)
      group_up(a, b, %{loot_rule: 0, loot_rule_threshold: 0, loot_threshold: 3, harvest_rule: 0})

      drops = gather_three(ctx, a)
      assert length(drops) >= 3
      assert Enum.all?(drops, &(Enum.sort(&1.members) == Enum.sort([a.guid, b.guid]) and MapSet.size(&1.can_loot) == 1))
      owners = drops |> Enum.sort_by(& &1.created_at) |> Enum.map(&(&1.can_loot |> MapSet.to_list() |> hd()))
      # the turns alternate between the two members
      assert owners |> Enum.chunk_every(2, 1, :discard) |> Enum.all?(fn [x, y] -> x != y end)
      assert MapSet.new(owners) == MapSet.new([a.guid, b.guid])
    end
  end

  test "creature spawns with harvesting data are exposed as HarvestUnit entities" do
    zones = BezgelorData.Store.get_all_spawn_zones()

    harvest_spawns =
      Enum.flat_map(zones, fn zone_data ->
        case BezgelorWorld.Zone.Creatures.world_spawn_defs(zone_data.world_id) do
          {:ok, defs, _designed} ->
            Enum.filter(defs, fn spawn ->
              not is_nil(BezgelorData.Tradeskills.harvest_node(spawn.creature_id))
            end)

          :error ->
            []
        end
      end)

    assert harvest_spawns != [], "expected game data to include harvestable creature spawns"
    assert Enum.all?(harvest_spawns, &(&1.entity_type == 5))
  end

  test "a node out of reach is refused", ctx do
    p = player("Faraway", level: 10)
    a = join(ctx.zone, p, :a)
    {:ok, _} = Tradeskills.learn(%{id: a.cid, name: a.name}, 13, 0)
    equip_tool(a.cid, 12_631)
    {guid, _} = node(ctx.world_id, @iron_node)
    :ok = Instance.update_creature(ctx.zone, guid, fn c -> put_in(c.entity.position, {0.0, 0.0, 0.0}) end)
    Instance.activate_unit(ctx.zone, a.guid, guid, :plain)
    sync(ctx.pid)
    assert Instance.get_creature(ctx.zone, guid) != nil
  end
end
