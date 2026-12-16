extends SceneTree

func _init() -> void:
    var tiles := FileAccess.get_file_as_bytes("res://tiles.bin")
    var heights := FileAccess.get_file_as_bytes("res://terrain.bin").to_float32_array()
    var previous := PackedInt32Array()
    for scenario in ["open", "detour", "closed"]:
        if scenario == "detour":
            tiles[10 * 48 + 24] = 0
        if scenario == "closed":
            heights[23 * 49 + 24] = -16.0
        var original_tiles := tiles.duplicate()
        var original_heights := heights.duplicate()
        var expected := FileAccess.get_file_as_bytes("res://" + scenario + ".bin").to_int32_array()
        var actual: PackedInt32Array = GeonomosProbe.route(tiles, heights)
        var dynamic_result: PackedInt32Array = ClassDB.class_call_static("GeonomosProbe", "route", tiles, heights)
        if expected.size() < 4 or expected != actual or expected != dynamic_result:
            push_error("Route report mismatch for " + scenario)
            quit(1)
            return
        if tiles != original_tiles or heights != original_heights:
            push_error("Borrowed input changed during " + scenario)
            quit(1)
            return
        if scenario == "open":
            previous = actual
        elif previous != FileAccess.get_file_as_bytes("res://open.bin").to_int32_array():
            push_error("A later request changed an earlier result")
            quit(1)
            return
        print("Godot ", scenario, " | ", actual[0], " cells | ", actual[1], " expansions")
    var short := tiles.slice(1)
    if not GeonomosProbe.route(short, heights).is_empty():
        push_error("Accepted a short input")
        quit(1)
        return
    heights[0] = NAN
    if not GeonomosProbe.route(tiles, heights).is_empty():
        push_error("Accepted a non-finite height")
        quit(1)
        return
    print("GEONOMOS_HOST_OK")
    quit(0)
