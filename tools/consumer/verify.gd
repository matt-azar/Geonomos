extends SceneTree

func check_terrain(heights: PackedFloat32Array, filename: String) -> bool:
    var data: PackedByteArray = GeonomosProbe.terrain(heights)
    var other: PackedByteArray = ClassDB.class_call_static("GeonomosProbe", "terrain", heights)
    if data.size() < 8 or data != FileAccess.get_file_as_bytes("res://" + filename) or data != other:
        return false
    var count := data.decode_u32(0)
    var elements := data.decode_u32(4)
    if count != 49 * 33 or elements != 48 * 32 * 6 or data.size() != 8 + count * 32 + elements * 4:
        return false
    var vertices := data.slice(8, 8 + count * 32).to_float32_array()
    var indices := data.slice(8 + count * 32).to_int32_array()
    var positions := PackedVector3Array()
    var normals := PackedVector3Array()
    var uvs := PackedVector2Array()
    for i in count:
        var k := i * 8
        var position := Vector3(vertices[k], vertices[k + 1], vertices[k + 2])
        var normal := Vector3(vertices[k + 3], vertices[k + 4], vertices[k + 5])
        var uv := Vector2(vertices[k + 6], vertices[k + 7])
        var expected := Vector3(i % 49, heights[i], floori(float(i) / 49.0))
        if position != expected or not normal.is_normalized() or normal.y <= 0.0:
            return false
        if not uv.is_equal_approx(Vector2(expected.x / 48.0, expected.z / 32.0)):
            return false
        positions.append(position)
        normals.append(normal)
        uvs.append(uv)
    for index in indices:
        if index < 0 or index >= count:
            return false
    for i in range(0, elements, 3):
        var a := positions[indices[i]]
        var b := positions[indices[i + 1]]
        var c := positions[indices[i + 2]]
        if (b - a).cross(c - a).y >= 0.0:
            return false
    var arrays := []
    arrays.resize(Mesh.ARRAY_MAX)
    arrays[Mesh.ARRAY_VERTEX] = positions
    arrays[Mesh.ARRAY_NORMAL] = normals
    arrays[Mesh.ARRAY_TEX_UV] = uvs
    arrays[Mesh.ARRAY_INDEX] = indices
    var mesh := ArrayMesh.new()
    mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
    if mesh.get_surface_count() != 1 or mesh.surface_get_array_len(0) != count or mesh.surface_get_array_index_len(0) != elements:
        return false
    print("Godot ", filename, " | ArrayMesh | ", count, " vertices | ", elements, " indices")
    return true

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
        if scenario != "detour" and not check_terrain(heights, "flooded.bin" if scenario == "closed" else "mesh.bin"):
            push_error("Terrain mismatch for " + scenario)
            quit(1)
            return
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
    if not GeonomosProbe.route(short, heights).is_empty() or not GeonomosProbe.terrain(heights.slice(1)).is_empty():
        push_error("Accepted a short input")
        quit(1)
        return
    heights[0] = NAN
    if not GeonomosProbe.route(tiles, heights).is_empty() or not GeonomosProbe.terrain(heights).is_empty():
        push_error("Accepted a non-finite height")
        quit(1)
        return
    print("GEONOMOS_HOST_OK")
    quit(0)
