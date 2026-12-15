package render

import vk "vendor:vulkan"
import stbi "vendor:stb/image"
import "vendor:cgltf"
import "core:log"
import "core:strings"
import "core:math/linalg"
import "core:encoding/base64"
import "core:path/filepath"
import "core:os"

ASSET_DIR :: #config(ASSET_DIR, ".")

// TODO: Find a better way to initialize the error texture and error models
g_error_texture: Texture
g_white_texture: Texture

LoadedGLTF :: struct {
    meshes:        []MeshAsset,
    images:        []Image,
    material_info: MaterialMetallicRoughnessGLTF,
    materials:     []MaterialMetallicRoughnessInstanceGLTF,
    scene_graph:   SceneGraph,
    samplers:      []vk.Sampler,
}

RenderObject :: struct {
    index_count:            u32,
    first_index:            u32,
    index_buffer:           vk.Buffer,         // index buffer for the mesh
    material:               ^MaterialInstance,
    transform:              float4x4,
    vertex_buffer_addr:     vk.DeviceAddress,
    instance_buffer_addr:   vk.DeviceAddress,  // If we are rendering multiple instances of this object, store the positions here
    instance_count:         u32,               // How many instances are we rendering?
}

MaterialPass :: enum {
    opaque,
    transparent,
}

MaterialInstance :: struct {
    pipeline:   Pipeline,
    descriptor: DescriptorSet,
    pass_type:  MaterialPass
}

MaterialMetallicRoughnessInstanceGLTF :: struct {
    using instance: MaterialInstance,
    constants: struct {
        color_factors:          float4,
        metal_rough_factors:    float2,
        alpha_cutoff:           f32,
    },

    resources: struct {
        color_texture:           Texture,
        metal_rough_texture:     Texture,
        constants_buffer:        Buffer,
    },
}

MaterialMetallicRoughnessGLTF :: struct {
    opaque_pipeline:        Pipeline,
    transparent_pipeline:   Pipeline,
    set_layout:             vk.DescriptorSetLayout,
}

GeometricSurface :: struct {
    start_index:    u32,
    count:          u32,
    material:       ^MaterialInstance
}

MeshBuffers :: struct {
    vertex_buffer:      Buffer,
    index_buffer:       Buffer,
    vertex_buffer_addr: vk.DeviceAddress
}

MeshAsset :: struct {
    name:           string,
    surfaces:       []GeometricSurface,
    mesh_buffers:   MeshBuffers,
}

MeshVertex :: struct {
    position:   float3,
    uv_x:       f32,
    normal:     float3,
    uv_y:       f32,
    color:      float4,
};

MeshNodeData     :: struct { mesh: ^MeshAsset }
ParticleNodeData :: struct { particle_system: ^CPUParticleSystem }

NodeData :: union {
    MeshNodeData,
    ParticleNodeData,
    // nil => empty transform node
}

SceneGraph :: struct {
    root:       ^SceneGraphNode,
    node_list:  []SceneGraphNode,
}

SceneGraphNode :: struct {
    parent:            ^SceneGraphNode,
    children:          []^SceneGraphNode,
    local_transform:   float4x4,
    world_transform:   float4x4,
    data:              NodeData,
}


material_metallic_roughness_instance_create :: proc(renderer: ^Renderer, gltf: MaterialMetallicRoughnessGLTF,
    color_texture, metal_rough_texture: Texture, color_factors: float4, metal_rough_factors: float2,
    alpha_cutoff: f32, pass_type: MaterialPass) -> MaterialMetallicRoughnessInstanceGLTF {

    material: MaterialMetallicRoughnessInstanceGLTF

    material.resources.color_texture = color_texture
    material.resources.metal_rough_texture = metal_rough_texture

    material.constants.color_factors = color_factors
    material.constants.metal_rough_factors = metal_rough_factors
    material.constants.alpha_cutoff = alpha_cutoff
    material.resources.constants_buffer = buffer_create(renderer, size_of(material.constants), 1, { .UNIFORM_BUFFER, .TRANSFER_DST }, .GPU_ONLY_ACCESS)
    buffer_write_data(renderer, &material.resources.constants_buffer, &material.constants, size_of(material.constants))

    material.descriptor = descriptor_set_create(renderer, gltf.set_layout)
    descriptor_writer_add_buffers(&renderer.descriptor_writer, &material.descriptor, 0,
        { material.resources.constants_buffer }, .UNIFORM_BUFFER)
    descriptor_writer_add_textures(&renderer.descriptor_writer, &material.descriptor, 1,
        { material.resources.color_texture }, .COMBINED_IMAGE_SAMPLER)
    descriptor_writer_add_textures(&renderer.descriptor_writer, &material.descriptor, 2,
        { material.resources.metal_rough_texture }, .COMBINED_IMAGE_SAMPLER)
    descriptor_writer_update_sets(&renderer.descriptor_writer, renderer)

    material.pass_type = pass_type
    switch pass_type {
    case .opaque:
        material.pipeline = gltf.opaque_pipeline
    case .transparent:
        material.pipeline = gltf.transparent_pipeline
    }

    return material
}

material_metallic_roughness_instance_destroy :: proc(material: ^MaterialMetallicRoughnessInstanceGLTF, renderer: ^Renderer) {
    buffer_destroy(renderer, &material.resources.constants_buffer)
    descriptor_set_destroy(&material.descriptor)
    material^ = {}
}

material_metallic_roughness_create :: proc(renderer: ^Renderer) -> MaterialMetallicRoughnessGLTF {

    material_metallic_roughness_build_pipelines :: proc(renderer: ^Renderer, material: ^MaterialMetallicRoughnessGLTF) {
        pipeline_cfg := pipeline_cfg_create()
        defer pipeline_cfg_destroy(&pipeline_cfg)

        shader := shader_module_create_from_file(renderer, "gltf_metallic_roughness.slang.spv")
        defer shader_module_destroy(renderer, shader)

        pipeline_cfg_add_shader(&pipeline_cfg, shader, { .VERTEX }, "vertex_main")
        pipeline_cfg_add_shader(&pipeline_cfg, shader, { .FRAGMENT }, "fragment_main")
        pipeline_cfg_add_push_constant_range(&pipeline_cfg, { .VERTEX, }, size_of(DrawPushConstants))

        pipeline_cfg_add_descriptor(&pipeline_cfg, renderer.scene_descriptor_layout)
        pipeline_cfg_add_descriptor(&pipeline_cfg, material.set_layout)

        pipeline_cfg_set_input_topology(&pipeline_cfg, .TRIANGLE_LIST)
        pipeline_cfg_set_polygon_mode(&pipeline_cfg, .FILL)
        pipeline_cfg_set_cull_mode(&pipeline_cfg, {}, .COUNTER_CLOCKWISE)
        pipeline_cfg_set_multisampling(&pipeline_cfg, { ._1 })
        pipeline_cfg_set_blending(&pipeline_cfg, .NONE)
        pipeline_cfg_set_depth_test(&pipeline_cfg, .GREATER_OR_EQUAL)
        pipeline_cfg_set_color_attachment_format(&pipeline_cfg, renderer.draw_image.format)
        pipeline_cfg_set_depth_attachment_format(&pipeline_cfg, renderer.depth_image.format)
        material.opaque_pipeline = pipeline_cfg_build_pipeline(&pipeline_cfg, renderer)

        pipeline_cfg_set_blending(&pipeline_cfg, .ADDITIVE)
        pipeline_cfg_set_depth_test(&pipeline_cfg, .NEVER)
        material.transparent_pipeline = pipeline_cfg_build_pipeline(&pipeline_cfg, renderer)
    }

    material: MaterialMetallicRoughnessGLTF
    descriptor_layout_builder_add_binding(&renderer.descriptor_layout_builder, 0, .UNIFORM_BUFFER, 1, { .VERTEX, .FRAGMENT })
    descriptor_layout_builder_add_binding(&renderer.descriptor_layout_builder, 1, .COMBINED_IMAGE_SAMPLER, 1, { .VERTEX, .FRAGMENT })
    descriptor_layout_builder_add_binding(&renderer.descriptor_layout_builder, 2, .COMBINED_IMAGE_SAMPLER, 1, { .VERTEX, .FRAGMENT })
    material.set_layout = descriptor_layout_builder_build(&renderer.descriptor_layout_builder, renderer)

    material_metallic_roughness_build_pipelines(renderer, &material)

    return material
}

material_metallic_roughness_destroy :: proc(material: ^MaterialMetallicRoughnessGLTF, renderer: ^Renderer) {
    pipeline_destroy(renderer, &material.opaque_pipeline)
    pipeline_destroy(renderer, &material.transparent_pipeline)
    // Textures are owned by the caller, and the set layout is owned by the cache, so don't worry about them here
    material^ = {}
}

// Send vertex and index data to the GPU by creating buffers and writing to them. Returns the created buffers.
@(private)
mesh_upload_to_GPU :: proc(renderer: ^Renderer, vertices: []MeshVertex, indices: []u32) -> MeshBuffers {
    vertex_buffer_size := u64(len(vertices) * size_of(MeshVertex))
    index_buffer_size := u64(len(indices) * size_of(u32))

    mesh: MeshBuffers
    mesh.vertex_buffer = buffer_create(renderer, vertex_buffer_size, 1, { .VERTEX_BUFFER, .TRANSFER_DST, .SHADER_DEVICE_ADDRESS }, .GPU_ONLY_ACCESS)
    addr_info := vk.BufferDeviceAddressInfo{
        sType = vk.StructureType.BUFFER_DEVICE_ADDRESS_INFO,
        buffer = mesh.vertex_buffer.handle
    }
    mesh.vertex_buffer_addr = vk.GetBufferDeviceAddress(renderer.logical_device, &addr_info)
    mesh.index_buffer = buffer_create(renderer, index_buffer_size, 1, { .INDEX_BUFFER, .TRANSFER_DST }, .GPU_ONLY_ACCESS)

    staging_buffer := buffer_create(renderer, vertex_buffer_size + index_buffer_size, 1, { .TRANSFER_SRC }, .CPU_WRITE)
    defer buffer_destroy(renderer, &staging_buffer)
    buffer_write_data(renderer, &staging_buffer, raw_data(vertices), vertex_buffer_size)
    buffer_write_data(renderer, &staging_buffer, raw_data(indices), index_buffer_size, vertex_buffer_size)

    UploadData :: struct {
        staging_buffer:     Buffer,
        vertex_buffer:      Buffer,
        index_buffer:       Buffer,
        vertex_buffer_size: u64,
        index_buffer_size:  u64,
    }

    upload_data := UploadData{
        staging_buffer      = staging_buffer,
        vertex_buffer       = mesh.vertex_buffer,
        index_buffer        = mesh.index_buffer,
        vertex_buffer_size  = vertex_buffer_size,
        index_buffer_size   = index_buffer_size
    }

    immediate_command_submit(renderer, &upload_data, proc(cmd: vk.CommandBuffer, user_data: rawptr) {
        data := (^UploadData)(user_data)

        vertex_copy := vk.BufferCopy{
            srcOffset = 0,
            dstOffset = 0,
            size      = vk.DeviceSize(data.vertex_buffer_size),
        }
        vk.CmdCopyBuffer(cmd, data.staging_buffer.handle, data.vertex_buffer.handle, 1, &vertex_copy)

        index_copy := vk.BufferCopy{
            srcOffset = vk.DeviceSize(data.vertex_buffer_size),
            dstOffset = 0,
            size      = vk.DeviceSize(data.index_buffer_size),
        }
        vk.CmdCopyBuffer(cmd, data.staging_buffer.handle, data.index_buffer.handle, 1, &index_copy)
    })

    return mesh
}

@(private)
mesh_buffers_destroy :: proc(renderer: ^Renderer, buffers: ^MeshBuffers) {
    buffer_destroy(renderer, &buffers.vertex_buffer)
    buffer_destroy(renderer, &buffers.index_buffer)
}

// Primitives

mesh_create_rectangle :: proc(renderer: ^Renderer, width, height: f32) -> ^MeshAsset {
    half_x_len := width / 2
    half_y_len := height / 2
    vertices := []MeshVertex{
        { position = {-half_x_len, -half_y_len, 0}, uv_x = 0, normal = {0, 0, 1}, uv_y = 0, color = {1, 1, 1, 1} }, // bottom-left
        { position = { half_x_len, -half_y_len, 0}, uv_x = 1, normal = {0, 0, 1}, uv_y = 0, color = {1, 1, 1, 1} }, // bottom-right
        { position = { half_x_len,  half_y_len, 0}, uv_x = 1, normal = {0, 0, 1}, uv_y = 1, color = {1, 1, 1, 1} }, // top-right
        { position = {-half_x_len,  half_y_len, 0}, uv_x = 0, normal = {0, 0, 1}, uv_y = 1, color = {1, 1, 1, 1} }, // top-left
    }
    indices := []u32{
        0, 1, 2,
        2, 3, 0,
    }

    mesh := new(MeshAsset)
    mesh.mesh_buffers = mesh_upload_to_GPU(renderer, vertices, indices)
    mesh.surfaces = make([]GeometricSurface, 1)
    mesh.surfaces[0] = { start_index = 0, count = u32(len(indices)) }

    return mesh
}
mesh_destroy :: proc(renderer: ^Renderer, mesh: ^MeshAsset) {
    mesh_buffers_destroy(renderer, &mesh.mesh_buffers)
    delete(mesh.surfaces)
    free(mesh)
}

load_gltf :: proc(renderer: ^Renderer, filename: string) -> LoadedGLTF {

    get_filter :: proc(filter: cgltf.filter_type) -> vk.Filter {
        switch filter {
        case .nearest:
            return .NEAREST
        case .nearest_mipmap_nearest:
            return .NEAREST
        case .nearest_mipmap_linear:
            return .NEAREST

        case .linear:
            return .LINEAR
        case .linear_mipmap_nearest:
            return .LINEAR
        case .linear_mipmap_linear:
            return .LINEAR
        case .undefined:
            return .LINEAR
        }
        return .LINEAR
    }

    get_mipmap_mode :: proc(filter: cgltf.filter_type) -> vk.SamplerMipmapMode {
        switch filter {
        case .nearest_mipmap_nearest:
            return .NEAREST
        case .linear_mipmap_nearest:
            return .NEAREST

        case .nearest_mipmap_linear:
            return .LINEAR
        case .linear_mipmap_linear:
            return .LINEAR
        case .nearest:
            return .LINEAR
        case .linear:
            return .LINEAR
        case .undefined:
            return .LINEAR
        }
        return .LINEAR
    }

    c_filename := strings.clone_to_cstring(filename)
    defer delete(c_filename)

    options: cgltf.options = {}
    data, result := cgltf.parse_file(options, c_filename);
    if (result != .success) {
        log.panicf("Failed to load GLTF file %s!", filename)
    }
    defer cgltf.free(data);

    if cgltf.load_buffers(options, data, c_filename) != .success {
        log.panicf("Failed to load GLTF buffers from %s!", filename)
    }

    gltf: LoadedGLTF
    gltf.material_info = material_metallic_roughness_create(renderer)

    // Create vulkan samplers from the gltf file
    gltf.samplers = make([]vk.Sampler, len(data.samplers))
    for sampler, i in data.samplers {
        sampler_info := vk.SamplerCreateInfo{
            sType = .SAMPLER_CREATE_INFO,
            maxLod = vk.LOD_CLAMP_NONE,
            minLod = 0,
            magFilter = get_filter(sampler.mag_filter),
            minFilter = get_filter(sampler.min_filter),
            mipmapMode = get_mipmap_mode(sampler.min_filter),
        }

        if vk.CreateSampler(renderer.logical_device, &sampler_info, nil, &gltf.samplers[i]) != .SUCCESS {
            log.panicf("Failed to create sampler from GLTF file %s!", filename)
        }
    }

    gltf.materials  = make([]MaterialMetallicRoughnessInstanceGLTF, len(data.materials) + 1)
    gltf.meshes     = make([]MeshAsset, len(data.meshes))
    gltf.images     = make([]Image, len(data.images))

    // Image loading function
    load_image_from_gltf :: proc(renderer: ^Renderer, image: cgltf.image) -> (Image, bool) {
        image_bytes: []byte
        ok := true
        need_cleanup := false // To free or not to free

        // Get the encoded image bytes in whichever form they come in.
        switch {
        case image.buffer_view != nil:
            view := image.buffer_view
            if view.buffer == nil || view.buffer.data == nil { ok = false; break }
            image_bytes = ([^]byte)(view.buffer.data)[view.offset:view.offset + view.size]

        case image.uri != nil:
            uri := string(image.uri)
            if strings.has_prefix(uri, "data:") {
                // The image data is encoded in the string
                comma_index := strings.index_rune(uri, ',')
                if comma_index < 0 { ok = false; break }
                decode_result: base64.Error
                image_bytes, decode_result = base64.decode(uri[comma_index + 1:], allocator = context.allocator)
                if decode_result != nil { ok = false; break }
            } else {
                // The image data is in another file. Load the entire thing into memory.
                c_uri := strings.clone_to_cstring(uri, context.allocator)
                defer delete(c_uri)
                decode_result := cgltf.decode_uri(transmute([^]byte)c_uri)
                if decode_result != 0 { ok = false; break }
                path, join_result := filepath.join({ ASSET_DIR, string(c_uri) })
                defer delete(path)
                if join_result != nil { ok = false; break }
                read_result: os.Error
                image_bytes, read_result = os.read_entire_file_from_path(path, context.allocator)
                if read_result != nil { ok = false; break }
            }
            need_cleanup = true

        case:
            ok = false
        }

        new_image: Image
        bytes_loaded: if ok {
            // Decode the bytes using stb. Feed in the raw data from memory
            width, height, channels: i32
            pixels := stbi.load_from_memory(raw_data(image_bytes), i32(len(image_bytes)), &width, &height, &channels, 4)
            defer stbi.image_free(pixels)
            if pixels == nil {
                ok = false
                break bytes_loaded
            } else {
                extent := vk.Extent3D{ u32(width), u32(height), 1 }
                new_image = image_create_from_data(renderer, pixels, extent, 0, .R8G8B8A8_UNORM, { .SAMPLED })
            }
        }

        if need_cleanup do delete(image_bytes)

        return new_image, ok
    }

    // Load in all the images
    for image, i in data.images {
        ok: bool
        gltf.images[i], ok = load_image_from_gltf(renderer, image)

        if !ok {
            log.warnf("Failed to load image %d from the GLTF file: %s", i, filename)
            gltf.images[i] = g_error_texture.image
        }

    }

    for material, i in data.materials {
        pass_type: MaterialPass = material.alpha_mode == .blend ? .transparent : .opaque
        alpha_cutoff: f32 = material.alpha_mode == .mask ? material.alpha_cutoff : 0

        // Set the color and metal_rough textures to white as a default
        color_texture: Texture = g_white_texture
        metal_rough_texture: Texture = g_white_texture

        // Extract the color texture from the gltf file if it exists
        tex_view := material.pbr_metallic_roughness.base_color_texture
        if tex_view.texture != nil {
            if tex_view.texture.image_ != nil do color_texture.image = gltf.images[cgltf.image_index(data, tex_view.texture.image_)]
            if tex_view.texture.sampler != nil do color_texture.sampler = gltf.samplers[cgltf.sampler_index(data, tex_view.texture.sampler)]
        }

        // Extract the metal_rough texture from the gltf file if it exists
        tex_view = material.pbr_metallic_roughness.metallic_roughness_texture
        if tex_view.texture != nil {
            if tex_view.texture.image_ != nil do metal_rough_texture.image = gltf.images[cgltf.image_index(data, tex_view.texture.image_)]
            if tex_view.texture.sampler != nil do metal_rough_texture.sampler = gltf.samplers[cgltf.sampler_index(data, tex_view.texture.sampler)]
        }

        gltf.materials[i] = material_metallic_roughness_instance_create(renderer, gltf.material_info, color_texture, metal_rough_texture,
            material.pbr_metallic_roughness.base_color_factor, float2{material.pbr_metallic_roughness.metallic_factor, material.pbr_metallic_roughness.roughness_factor},
            alpha_cutoff, pass_type)
    }

    // Create default material (glTF spec says: white, metallic 1, roughness 1)
    default_material := &gltf.materials[len(data.materials)]
    default_material^ = material_metallic_roughness_instance_create(renderer, gltf.material_info,
        g_white_texture, g_white_texture, { 1, 1, 1, 1 }, { 1, 1 }, 0, .opaque)


    // Now we load in all the meshes and store them in the mesh array
    indices := make([dynamic]u32)
    vertices := make([dynamic]MeshVertex)
    defer delete(indices)
    defer delete(vertices)
    for mesh, m in data.meshes {
        gltf.meshes[m].name = string(mesh.name)
        gltf.meshes[m].surfaces = make([]GeometricSurface, len(mesh.primitives))

        clear(&indices)
        clear(&vertices)

        // Load the primitive's indices
        for primitive, p in mesh.primitives {
            new_surface: GeometricSurface
            new_surface.start_index = u32(len(indices))
            new_surface.count = u32(primitive.indices.count)
            new_surface.material = primitive.material != nil ? &gltf.materials[cgltf.material_index(data, primitive.material)].instance : &default_material.instance

            first_vertex := uint(len(vertices))
            reserve(&indices, uint(len(indices)) + primitive.indices.count)
            for i in 0..<primitive.indices.count {
                append(&indices, u32(cgltf.accessor_read_index(primitive.indices, i)) + u32(first_vertex))
            }

            // Find the accessors for the other quantities
            vertexpos_accessor: ^cgltf.accessor = nil
            normal_accessor:    ^cgltf.accessor = nil
            uv_accessor:        ^cgltf.accessor = nil
            color_accessor:     ^cgltf.accessor = nil
            for attribute, i in primitive.attributes {
                #partial switch attribute.type {
                case .position:
                   vertexpos_accessor = attribute.data
                case .normal:
                    if attribute.index == 0 do normal_accessor = attribute.data
                case .texcoord:
                    // There may be multiple sets of uv
                    if attribute.index == 0 do uv_accessor = attribute.data
                case .color:
                    // There may be multiple sets of color
                    if attribute.index == 0 do color_accessor = attribute.data
                }
            }

            // Load vertices
            reserve(&vertices, uint(len(vertices) + vertexpos_accessor.count))
            for i in 0..<vertexpos_accessor.count {
                vertex := MeshVertex{
                    position = 0,
                    normal = { 1, 0, 0},
                    color = 1,
                    uv_x = 0,
                    uv_y = 0,
                }
                if !cgltf.accessor_read_float(vertexpos_accessor, i, &vertex.position[0], 3) do log.panic("Failed to read vertex pos")
                append(&vertices, vertex)
            }

            // Load normals
            if normal_accessor != nil {
                for i in 0..<normal_accessor.count {
                    if !cgltf.accessor_read_float(normal_accessor, i, &vertices[i + first_vertex].normal[0], 3) do log.panic("Failed to read vertex normal")
                }
            }

            // Load texture coords
            if uv_accessor != nil {
                for i in 0..<uv_accessor.count {
                    uv: float2
                    if !cgltf.accessor_read_float(uv_accessor, i, &uv[0], 2) do log.panic("Failed to read vertex uv")
                    vertices[i + first_vertex].uv_x = uv.x
                    vertices[i + first_vertex].uv_y = uv.y
                }
            }

            // Load colors
            if color_accessor != nil {
                for i in 0..<color_accessor.count {
                    if !cgltf.accessor_read_float(color_accessor, i, &vertices[i + first_vertex].color[0], 4) do log.panic("Failed to read vertex color")
                }
            }

            gltf.meshes[m].surfaces[p] = new_surface
        }

        gltf.meshes[m].mesh_buffers = mesh_upload_to_GPU(renderer, vertices[:], indices[:])
    }

    // Now that the meshes are loaded, we build the scene graph from the nodes in the gltf file
    node_count := len(data.nodes)
    gltf.scene_graph.node_list = make([]SceneGraphNode, node_count + 1)
    gltf.scene_graph.root = &gltf.scene_graph.node_list[node_count]
    gltf.scene_graph.root.local_transform = 1

    // The first pass will just load all the nodes
    for &node, i in data.nodes {
        new_node := &gltf.scene_graph.node_list[i]

        if node.mesh != nil {
            new_node.data = MeshNodeData{ mesh = &gltf.meshes[cgltf.mesh_index(data, node.mesh)] }
        }

        // Also fill the local transform. The world transform is computed once the scene hierarchy is built
        if node.has_matrix {
            new_node.local_transform = transmute(float4x4)node.matrix_
        } else {
            translation: float3     = node.has_translation ? node.translation                      : 0
            rotation: quaternion128 = node.has_rotation    ? transmute(quaternion128)node.rotation : 1
            scale: float3           = node.has_scale       ? node.scale                            : 1
            new_node.local_transform = linalg.matrix4_from_trs_f32(translation, rotation, scale)
        }
    }

    // Now do a second pass to build the parent-child relationships
    for i in 0..<node_count {
        gltf_node := &data.nodes[i]
        node      := &gltf.scene_graph.node_list[i]

        node.children = make([]^SceneGraphNode, len(gltf_node.children))
        for gltf_child, c in gltf_node.children {
            child := &gltf.scene_graph.node_list[cgltf.node_index(data, gltf_child)]
            child.parent = node
            node.children[c] = child
        }
    }

    // Now to organize by scenes
    scene := data.scene // This is what the gltf file thinks should be the active scene index
    // If there are scenes but none is chosen, then default to the first one.
    // We are assuming there wouldn't be a scene selected if there were no scenes in the file.
    if scene == nil && len(data.scenes) > 0 do scene = &data.scenes[0]

    root_nodes := make([dynamic]^SceneGraphNode)
    if scene != nil {
        // scene.nodes only contains the root nodes of the scene
        for node in scene.nodes {
            append(&root_nodes, &gltf.scene_graph.node_list[cgltf.node_index(data, node)])
        }
    } else {
        // No scene, just a collection of assets. So every node with no parent is a root node
        for node, i in data.nodes {
            if node.parent == nil do append(&root_nodes, &gltf.scene_graph.node_list[i])
        }
    }
    // All scene root nodes fall under an empty scene graph node
    gltf.scene_graph.root.children = root_nodes[:]
    for child in gltf.scene_graph.root.children do child.parent = gltf.scene_graph.root

    scene_node_update_transforms(gltf.scene_graph.root, 1)

    return gltf
}

loaded_gltf_destroy :: proc(renderer: ^Renderer, gltf: ^LoadedGLTF) {
    for &node in gltf.scene_graph.node_list do delete(node.children)
    delete(gltf.scene_graph.node_list)

    for &mesh in gltf.meshes {
        mesh_buffers_destroy(renderer, &mesh.mesh_buffers)
        delete(mesh.surfaces)
    }
    delete(gltf.meshes)

    for &material in gltf.materials do material_metallic_roughness_instance_destroy(&material, renderer)
    delete(gltf.materials)
    material_metallic_roughness_destroy(&gltf.material_info, renderer)

    for sampler in gltf.samplers do vk.DestroySampler(renderer.logical_device, sampler, nil)
    delete(gltf.samplers)
    // Images that failed to load alias g_error_texture, which is owned globally, so skip those
    for &image in gltf.images {
        if image.handle != g_error_texture.handle do image_destroy(renderer, &image)
    }
    delete(gltf.images)

    gltf^ = {}
}

scene_node_update_transforms :: proc(node: ^SceneGraphNode, parent_world_transform: float4x4) {
    node.world_transform = parent_world_transform * node.local_transform
    for child in node.children {
        scene_node_update_transforms(child, node.world_transform)
    }
}

// Converts MeshAsset to a RenderObject
mesh_asset_get_render_object :: proc(node: ^SceneGraphNode, render_object_list: ^[dynamic]RenderObject, transform: float4x4) {
    mesh := node.data.(MeshNodeData).mesh
    for surface in mesh.surfaces {
        append(render_object_list, RenderObject{
            index_count = surface.count,
            first_index = surface.start_index,
            index_buffer = mesh.mesh_buffers.index_buffer.handle,
            material = surface.material,
            transform = transform,
            vertex_buffer_addr = mesh.mesh_buffers.vertex_buffer_addr,
            instance_count = 1,
            instance_buffer_addr = 0,
        })
    }
}

scene_graph_get_render_objects :: proc(graph: ^SceneGraph, render_object_list: ^[dynamic]RenderObject) {
    if graph == nil || graph.root == nil do return
    // Traverse the scene graph, building render objects and adding them to the list.
    stack := make([dynamic]^SceneGraphNode, 0, 64)
    defer delete(stack)
    append(&stack, graph.root)
    for len(stack) > 0 {
        node := pop(&stack)

        // Add it to the render_object_list
        switch node_type in node.data {
        case MeshNodeData:
            mesh_asset_get_render_object(node, render_object_list, node.world_transform)
        case ParticleNodeData:
            particle_system_get_render_object(node, render_object_list, node.world_transform)
        case:
            // Nothing to draw, don't add anything to the render list
        }

        // Push each child on to the stack in reverse order so they get popped in a consistent ordering
        #reverse for child in node.children do append(&stack, child)
    }
}

scene_graph_create :: proc() -> SceneGraph {
    return SceneGraph{ root = nil }
}
