// Test-only Godot host, compiled against the installed editor's own header.
// No Godot types or engine method hashes enter Zig or the Geonomos package.
#include "gdextension_interface.h"
#include "host_api.h"
#include <stddef.h>
#include <stdint.h>

extern size_t probe_capacity(void);
extern size_t probe_solve(const uint8_t *, size_t, const float *, size_t, int32_t *, size_t);
extern size_t probe_surface_size(void);
extern size_t probe_surface(const float *, size_t, uint8_t *, size_t);

#define BYTES GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY
#define FLOATS GDEXTENSION_VARIANT_TYPE_PACKED_FLOAT32_ARRAY
#define INTS GDEXTENSION_VARIANT_TYPE_PACKED_INT32_ARRAY
#define NAME GDEXTENSION_VARIANT_TYPE_STRING_NAME

static GDExtensionClassLibraryPtr library;
static GDExtensionInterfaceClassdbRegisterExtensionClass6 register_class;
static GDExtensionInterfaceClassdbUnregisterExtensionClass unregister_class;
static GDExtensionInterfaceClassdbRegisterExtensionClassMethod register_method;
static GDExtensionInterfaceStringNameNewWithUtf8Chars make_name;
static GDExtensionInterfaceVariantGetPtrBuiltinMethod builtin;
static GDExtensionInterfaceVariantGetType type_of;
static GDExtensionInterfacePackedByteArrayOperatorIndexConst byte_at;
static GDExtensionInterfacePackedByteArrayOperatorIndex byte_mut;
static GDExtensionInterfacePackedFloat32ArrayOperatorIndexConst float_at;
static GDExtensionInterfacePackedInt32ArrayOperatorIndex int_at;
static GDExtensionPtrConstructor make_ints, make_string, make_bytes;
static GDExtensionPtrDestructor drop_bytes, drop_floats, drop_ints, drop_name, drop_string;
static GDExtensionTypeFromVariantConstructorFunc read_bytes, read_floats;
static GDExtensionVariantFromTypeConstructorFunc return_ints, return_bytes;
static GDExtensionPtrBuiltInMethod byte_size, float_size, int_resize, byte_resize;
static HostName class_name;
static int registered;

static int resize_result(GDExtensionPtrBuiltInMethod resize, void *array, int64_t count) {
    const void *args[] = { &count };
    int64_t result = -1;
    resize(array, args, &result, 1);
    return result == 0;
}

// Godot provides constructed packed arrays for ptrcall. Resize the caller's
// result and write directly into its private storage. Borrow input for the
// duration of this call only. A malformed buffer returns an empty result.
static void route(void *user, void *object, const void *const *args, void *out) {
    (void)user;
    (void)object;
    int64_t n = 0, h = 0;
    byte_size((void *)args[0], NULL, &n, 0);
    float_size((void *)args[1], NULL, &h, 0);
    const size_t cap = probe_capacity();
    if (n <= 0 || h <= 0 || !resize_result(int_resize, out, (int64_t)cap)) {
        resize_result(int_resize, out, 0);
        return;
    }
    const uint8_t *tiles = byte_at(args[0], 0);
    const float *heights = float_at(args[1], 0);
    int32_t *output = int_at(out, 0);
    size_t length = 0;
    if (tiles && heights && output)
        length = probe_solve(tiles, (size_t)n, heights, (size_t)h, output, cap);
    resize_result(int_resize, out, (int64_t)length);
}

static void call_route(void *user, void *object, const void *const *args,
                       GDExtensionInt count, void *out, GDExtensionCallError *error) {
    *error = (GDExtensionCallError){ .error = GDEXTENSION_CALL_OK };
    if (count != 2) {
        error->error = count < 2 ? GDEXTENSION_CALL_ERROR_TOO_FEW_ARGUMENTS : GDEXTENSION_CALL_ERROR_TOO_MANY_ARGUMENTS;
        error->expected = 2;
        return;
    }
    const GDExtensionVariantType types[] = { BYTES, FLOATS };
    for (int i = 0; i < 2; ++i) {
        if (type_of(args[i]) == types[i]) continue;
        error->error = GDEXTENSION_CALL_ERROR_INVALID_ARGUMENT;
        error->argument = i;
        error->expected = types[i];
        return;
    }
    HostBytes tiles;
    HostFloats heights;
    HostInts result;
    read_bytes(&tiles, (void *)args[0]);
    read_floats(&heights, (void *)args[1]);
    make_ints(&result, NULL);
    const void *inputs[] = { &tiles, &heights };
    route(user, object, inputs, &result);
    return_ints(out, &result);
    drop_ints(&result);
    drop_floats(&heights);
    drop_bytes(&tiles);
}

static void terrain(void *user, void *object, const void *const *args, void *out) {
    (void)user;
    (void)object;
    int64_t h = 0;
    float_size((void *)args[0], NULL, &h, 0);
    const size_t cap = probe_surface_size();
    if (h <= 0 || !resize_result(byte_resize, out, (int64_t)cap)) {
        resize_result(byte_resize, out, 0);
        return;
    }
    const float *heights = float_at(args[0], 0);
    uint8_t *output = byte_mut(out, 0);
    if (!heights || !output || probe_surface(heights, (size_t)h, output, cap) != cap)
        resize_result(byte_resize, out, 0);
}

static void call_terrain(void *user, void *object, const void *const *args,
                         GDExtensionInt count, void *out, GDExtensionCallError *error) {
    *error = (GDExtensionCallError){ .error = GDEXTENSION_CALL_OK };
    if (count != 1) {
        error->error = count < 1 ? GDEXTENSION_CALL_ERROR_TOO_FEW_ARGUMENTS : GDEXTENSION_CALL_ERROR_TOO_MANY_ARGUMENTS;
        error->expected = 1;
        return;
    }
    if (type_of(args[0]) != FLOATS) {
        error->error = GDEXTENSION_CALL_ERROR_INVALID_ARGUMENT;
        error->argument = 0;
        error->expected = FLOATS;
        return;
    }
    HostFloats heights;
    HostBytes result;
    read_floats(&heights, (void *)args[0]);
    make_bytes(&result, NULL);
    const void *inputs[] = { &heights };
    terrain(user, object, inputs, &result);
    return_bytes(out, &result);
    drop_bytes(&result);
    drop_floats(&heights);
}

static void free_instance(void *user, void *instance) {
    (void)user;
    (void)instance;
}

static void initialize(void *user, GDExtensionInitializationLevel level) {
    (void)user;
    if (level != GDEXTENSION_INITIALIZATION_SCENE) return;
    HostName size, resize;
    make_name(&size, "size");
    make_name(&resize, "resize");
    byte_size = builtin(BYTES, &size, BYTE_SIZE_HASH);
    byte_resize = builtin(BYTES, &resize, BYTE_RESIZE_HASH);
    float_size = builtin(FLOATS, &size, FLOAT_SIZE_HASH);
    int_resize = builtin(INTS, &resize, INT_RESIZE_HASH);
    drop_name(&size);
    drop_name(&resize);
    if (!byte_size || !float_size || !int_resize || !byte_resize) return;

    HostName parent, method, empty, tiles, heights;
    HostString hint;
    make_name(&class_name, "GeonomosProbe");
    make_name(&parent, "Object");
    make_name(&method, "route");
    make_name(&empty, "");
    make_name(&tiles, "tiles");
    make_name(&heights, "heights");
    make_string(&hint, NULL);

    const GDExtensionClassCreationInfo6 info = {
        .is_abstract = 1, .is_exposed = 1, .free_instance_func = free_instance,
    };
    register_class(library, &class_name, &parent, &info);
    GDExtensionPropertyInfo arguments[] = {
        { .type = BYTES, .name = &tiles, .class_name = &empty, .hint_string = &hint },
        { .type = FLOATS, .name = &heights, .class_name = &empty, .hint_string = &hint },
    };
    GDExtensionClassMethodArgumentMetadata meta[2] = { 0, 0 };
    GDExtensionPropertyInfo result = { .type = INTS, .name = &empty, .class_name = &empty, .hint_string = &hint };
    const GDExtensionClassMethodInfo definition = {
        .name = &method, .call_func = call_route, .ptrcall_func = route,
        .method_flags = GDEXTENSION_METHOD_FLAG_NORMAL | GDEXTENSION_METHOD_FLAG_STATIC,
        .has_return_value = 1, .return_value_info = &result, .argument_count = 2,
        .arguments_info = arguments, .arguments_metadata = meta,
    };
    register_method(library, &class_name, &definition);
    HostName terrain_method;
    make_name(&terrain_method, "terrain");
    GDExtensionPropertyInfo mesh = { .type = BYTES, .name = &empty, .class_name = &empty, .hint_string = &hint };
    const GDExtensionClassMethodInfo surface = {
        .name = &terrain_method, .call_func = call_terrain, .ptrcall_func = terrain,
        .method_flags = GDEXTENSION_METHOD_FLAG_NORMAL | GDEXTENSION_METHOD_FLAG_STATIC,
        .has_return_value = 1, .return_value_info = &mesh, .argument_count = 1,
        .arguments_info = &arguments[1], .arguments_metadata = meta,
    };
    register_method(library, &class_name, &surface);
    drop_name(&terrain_method);
    registered = 1;
    drop_string(&hint);
    drop_name(&heights);
    drop_name(&tiles);
    drop_name(&empty);
    drop_name(&method);
    drop_name(&parent);
}

static void deinitialize(void *user, GDExtensionInitializationLevel level) {
    (void)user;
    if (!registered || level != GDEXTENSION_INITIALIZATION_SCENE) return;
    unregister_class(library, &class_name);
    drop_name(&class_name);
    registered = 0;
}

#ifdef _WIN32
__declspec(dllexport)
#else
__attribute__((visibility("default")))
#endif
GDExtensionBool probe_init(GDExtensionInterfaceGetProcAddress get,
        GDExtensionClassLibraryPtr owner, GDExtensionInitialization *init) {
    library = owner;
    GDExtensionInterfaceVariantGetPtrConstructor constructor;
    GDExtensionInterfaceVariantGetPtrDestructor destructor;
    GDExtensionInterfaceGetVariantToTypeConstructor to_type;
    GDExtensionInterfaceGetVariantFromTypeConstructor from_type;
    // Godot erases the signature at lookup. Restore the exact generated
    // typedef at each call site as required by get_proc_address.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type-mismatch"
#define LOAD(dest, type, key) do { \
    dest = (GDExtensionInterface##type)get(key); \
    if (!dest) return 0; \
} while (0)
    LOAD(constructor, VariantGetPtrConstructor, "variant_get_ptr_constructor");
    LOAD(destructor, VariantGetPtrDestructor, "variant_get_ptr_destructor");
    LOAD(to_type, GetVariantToTypeConstructor, "get_variant_to_type_constructor");
    LOAD(from_type, GetVariantFromTypeConstructor, "get_variant_from_type_constructor");
    LOAD(builtin, VariantGetPtrBuiltinMethod, "variant_get_ptr_builtin_method");
    LOAD(type_of, VariantGetType, "variant_get_type");
    LOAD(make_name, StringNameNewWithUtf8Chars, "string_name_new_with_utf8_chars");
    LOAD(register_class, ClassdbRegisterExtensionClass6, "classdb_register_extension_class6");
    LOAD(unregister_class, ClassdbUnregisterExtensionClass, "classdb_unregister_extension_class");
    LOAD(register_method, ClassdbRegisterExtensionClassMethod, "classdb_register_extension_class_method");
    LOAD(byte_at, PackedByteArrayOperatorIndexConst, "packed_byte_array_operator_index_const");
    LOAD(byte_mut, PackedByteArrayOperatorIndex, "packed_byte_array_operator_index");
    LOAD(float_at, PackedFloat32ArrayOperatorIndexConst, "packed_float32_array_operator_index_const");
    LOAD(int_at, PackedInt32ArrayOperatorIndex, "packed_int32_array_operator_index");
#undef LOAD
#pragma clang diagnostic pop
    read_bytes = to_type(BYTES);
    read_floats = to_type(FLOATS);
    return_ints = from_type(INTS);
    return_bytes = from_type(BYTES);
    make_bytes = constructor(BYTES, 0);
    make_ints = constructor(INTS, 0);
    make_string = constructor(GDEXTENSION_VARIANT_TYPE_STRING, 0);
    drop_bytes = destructor(BYTES);
    drop_floats = destructor(FLOATS);
    drop_ints = destructor(INTS);
    drop_name = destructor(NAME);
    drop_string = destructor(GDEXTENSION_VARIANT_TYPE_STRING);
    if (!read_bytes || !read_floats || !return_ints || !return_bytes || !make_ints || !make_bytes || !make_string ||
        !drop_bytes || !drop_floats || !drop_ints || !drop_name || !drop_string) return 0;
    *init = (GDExtensionInitialization){
        .minimum_initialization_level = GDEXTENSION_INITIALIZATION_SCENE,
        .initialize = initialize, .deinitialize = deinitialize,
    };
    return 1;
}
