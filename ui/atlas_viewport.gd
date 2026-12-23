class_name AtlasViewport
extends Control

signal piece_selected(idx: int)
signal piece_modified
signal push_undo_requested
signal cursor_moved(text: String)

enum ToolMode { TRANSFORM, PERSPECTIVE }
enum DragMode { NONE, PAN, MOVE, SCALE, ROTATE, WARP }

var tool_mode := ToolMode.TRANSFORM
var use_nearest := false
var cam := Vector2(-32, -32)
var zoom := 1.0
var space_held := false

var pieces: Array[RipperModels.AtlasPiece] = []
var global_filters: FilterStack = null
var selected_idx := -1
var atlas_w := 0
var atlas_h := 0
var tight_w := 0
var tight_h := 0

var _shader: Shader
var _shader_blur_h: Shader
var _shader_combine_v: Shader
var _pipeline_root: Node
var _piece_layer: Node2D
var _overlay: Control

var _piece_pipelines: Array = [] # Array of _PieceGpuPipeline or null (parallel to pieces)
var _direct_nodes: Array[Control] = [] # Direct display nodes on _piece_layer (when no global unsharp)
var _atlas_base_vp: SubViewport = null
var _atlas_piece_nodes: Array[Control] = [] # Piece nodes inside _atlas_base_vp (when global unsharp active)
var _global_chain: _FilterGpuChain = null
var _global_display: TextureRect = null

class _FilterGpuChain:
	var root: Node
	var shader_blur_h: Shader
	var shader_combine_v: Shader
	var passes: Array[SubViewport] = []

	func _init(parent: Node, p_blur_h: Shader, p_combine_v: Shader) -> void:
		shader_blur_h = p_blur_h
		shader_combine_v = p_combine_v
		root = Node.new()
		parent.add_child(root)

	func cleanup() -> void:
		for vp in passes:
			if is_instance_valid(vp):
				if vp.get_parent():
					vp.get_parent().remove_child(vp)
				vp.queue_free()
		passes.clear()
		if is_instance_valid(root):
			if root.get_parent():
				root.get_parent().remove_child(root)
			root.queue_free()

	func _ensure_pass(idx: int, sz: Vector2i, shader: Shader) -> SubViewport:
		while passes.size() <= idx:
			var vp := SubViewport.new()
			vp.transparent_bg = true
			vp.disable_3d = true
			vp.handle_input_locally = false
			vp.gui_disable_input = true
			vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
			vp.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
			var cr := ColorRect.new()
			cr.name = "Quad"
			cr.mouse_filter = Control.MOUSE_FILTER_IGNORE
			var mat := ShaderMaterial.new()
			mat.shader = shader
			cr.material = mat
			vp.add_child(cr)
			root.add_child(vp)
			passes.append(vp)

		var vp := passes[idx]
		if vp.size != sz:
			vp.size = sz
		var cr: ColorRect = vp.get_node("Quad")
		cr.position = Vector2.ZERO
		cr.size = Vector2(sz)
		var mat: ShaderMaterial = cr.material
		if mat.shader != shader:
			mat.shader = shader
		return vp

	func _trim_passes(used_count: int) -> void:
		while passes.size() > used_count:
			var vp: SubViewport = passes.pop_back()
			if is_instance_valid(vp):
				if vp.get_parent():
					vp.get_parent().remove_child(vp)
				vp.queue_free()

	func sync(input_tex: Texture2D, sz: Vector2i, origin_offset: Vector2i, mods: Array[FilterStack.FilterModifier], unpremultiply_first: bool) -> Texture2D:
		var safe_sz := Vector2i(maxi(1, sz.x), maxi(1, sz.y))
		var cur_tex: Texture2D = input_tex
		var cur_premul := unpremultiply_first
		var pass_idx := 0

		# Split mods into leading point filters + sequence of (unsharp_mod, trailing_point_mods)
		var leading: Array[FilterStack.FilterModifier] = []
		var stages: Array = []
		var idx := 0
		while idx < mods.size():
			var m := mods[idx]
			if not m.enabled:
				idx += 1
				continue
			if m.type == FilterStack.FilterType.UNSHARP_MASK:
				var trailing: Array[FilterStack.FilterModifier] = []
				idx += 1
				while idx < mods.size():
					var nm := mods[idx]
					if nm.enabled:
						if nm.type == FilterStack.FilterType.UNSHARP_MASK:
							break
						trailing.append(nm)
					idx += 1
				stages.append({"unsharp": m, "trailing": trailing})
			else:
				leading.append(m)
				idx += 1

		if not leading.is_empty():
			var vp := _ensure_pass(pass_idx, safe_sz, shader_combine_v)
			pass_idx += 1
			var mat: ShaderMaterial = vp.get_node("Quad").material
			mat.set_shader_parameter("orig_tex", cur_tex)
			mat.set_shader_parameter("blur_h_tex", cur_tex)
			mat.set_shader_parameter("radius", 0.0)
			mat.set_shader_parameter("amount", 0.0)
			mat.set_shader_parameter("threshold", 0.0)
			mat.set_shader_parameter("unpremultiply_orig", cur_premul)
			mat.set_shader_parameter("origin_offset", origin_offset)
			var packed := FilterStack.pack_list_for_shader(leading)
			mat.set_shader_parameter("filter_count", packed["count"])
			mat.set_shader_parameter("filter_types", packed["types"])
			mat.set_shader_parameter("filter_params", packed["params"])
			cur_tex = vp.get_texture()
			cur_premul = false

		for st in stages:
			var u: FilterStack.FilterModifier = st["unsharp"]
			var trailing: Array[FilterStack.FilterModifier] = st["trailing"]

			var vp_h := _ensure_pass(pass_idx, safe_sz, shader_blur_h)
			pass_idx += 1
			var mat_h: ShaderMaterial = vp_h.get_node("Quad").material
			mat_h.set_shader_parameter("src_tex", cur_tex)
			mat_h.set_shader_parameter("radius", u.params.x)
			mat_h.set_shader_parameter("unpremultiply_input", cur_premul)

			var vp_v := _ensure_pass(pass_idx, safe_sz, shader_combine_v)
			pass_idx += 1
			var mat_v: ShaderMaterial = vp_v.get_node("Quad").material
			mat_v.set_shader_parameter("orig_tex", cur_tex)
			mat_v.set_shader_parameter("blur_h_tex", vp_h.get_texture())
			mat_v.set_shader_parameter("radius", u.params.x)
			mat_v.set_shader_parameter("amount", u.params.y)
			mat_v.set_shader_parameter("threshold", u.params.z)
			mat_v.set_shader_parameter("unpremultiply_orig", cur_premul)
			mat_v.set_shader_parameter("origin_offset", origin_offset)
			var packed := FilterStack.pack_list_for_shader(trailing)
			mat_v.set_shader_parameter("filter_count", packed["count"])
			mat_v.set_shader_parameter("filter_types", packed["types"])
			mat_v.set_shader_parameter("filter_params", packed["params"])

			cur_tex = vp_v.get_texture()
			cur_premul = false

		_trim_passes(pass_idx)
		return cur_tex

class _PieceGpuPipeline:
	var root: Node
	var base_vp: SubViewport
	var base_quad: ColorRect
	var chain: _FilterGpuChain

	func _init(parent: Node, p_homog: Shader, p_blur_h: Shader, p_combine_v: Shader) -> void:
		root = Node.new()
		parent.add_child(root)

		base_vp = SubViewport.new()
		base_vp.transparent_bg = true
		base_vp.disable_3d = true
		base_vp.handle_input_locally = false
		base_vp.gui_disable_input = true
		base_vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		base_vp.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
		base_quad = ColorRect.new()
		base_quad.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var mat := ShaderMaterial.new()
		mat.shader = p_homog
		base_quad.material = mat
		base_vp.add_child(base_quad)
		root.add_child(base_vp)

		chain = _FilterGpuChain.new(root, p_blur_h, p_combine_v)

	func cleanup() -> void:
		if chain != null:
			chain.cleanup()
			chain = null
		if is_instance_valid(base_vp):
			if base_vp.get_parent():
				base_vp.get_parent().remove_child(base_vp)
			base_vp.queue_free()
		if is_instance_valid(root):
			if root.get_parent():
				root.get_parent().remove_child(root)
			root.queue_free()

	func sync(p: RipperModels.AtlasPiece, p_use_nearest: bool, trailing_global: FilterStack) -> Texture2D:
		var sz := Vector2i(maxi(1, p.bbox.size.x), maxi(1, p.bbox.size.y))
		if base_vp.size != sz:
			base_vp.size = sz
		base_quad.position = Vector2.ZERO
		base_quad.size = Vector2(sz)

		# Split piece filters into leading point filters (run in base_vp) and unsharp+rest (run in chain)
		var leading: Array[FilterStack.FilterModifier] = []
		var rest: Array[FilterStack.FilterModifier] = []
		var seen_unsharp := false
		for m in p.filters.items:
			if not m.enabled:
				continue
			if not seen_unsharp and m.type != FilterStack.FilterType.UNSHARP_MASK:
				leading.append(m)
			else:
				seen_unsharp = true
				rest.append(m)
		if trailing_global != null:
			for m in trailing_global.items:
				if m.enabled:
					rest.append(m)

		var mat: ShaderMaterial = base_quad.material
		mat.set_shader_parameter("piece_tex", p.tex)
		mat.set_shader_parameter("bbox_min", Vector2(p.bbox.position))
		mat.set_shader_parameter("bbox_size", Vector2(p.bbox.size))
		mat.set_shader_parameter("inv_h0", Vector3(p.inv_h[0], p.inv_h[1], p.inv_h[2]))
		mat.set_shader_parameter("inv_h1", Vector3(p.inv_h[3], p.inv_h[4], p.inv_h[5]))
		mat.set_shader_parameter("inv_h2", Vector3(p.inv_h[6], p.inv_h[7], p.inv_h[8]))
		mat.set_shader_parameter("flip_h", p.flip_h)
		mat.set_shader_parameter("flip_v", p.flip_v)
		mat.set_shader_parameter("use_nearest", p_use_nearest)
		var packed := FilterStack.pack_list_for_shader(leading)
		mat.set_shader_parameter("filter_count", packed["count"])
		mat.set_shader_parameter("filter_types", packed["types"])
		mat.set_shader_parameter("filter_params", packed["params"])

		return chain.sync(base_vp.get_texture(), sz, p.bbox.position, rest, true)

var _drag_mode := DragMode.NONE
var _active_handle := -1
var _drag_start_screen := Vector2.ZERO
var _drag_start_world := Vector2.ZERO
var _drag_orig_cam := Vector2.ZERO
var _drag_orig_piece: RipperModels.AtlasPiece

func _ready() -> void:
	clip_contents = true
	mouse_filter = Control.MOUSE_FILTER_PASS
	_shader = load("res://shaders/piece_homography.gdshader")
	_shader_blur_h = load("res://shaders/unsharp_blur_h.gdshader")
	_shader_combine_v = load("res://shaders/unsharp_combine_v.gdshader")

	_pipeline_root = Node.new()
	add_child(_pipeline_root)

	_piece_layer = Node2D.new()
	add_child(_piece_layer)

	_overlay = Control.new()
	_overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
	_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_overlay)

	draw.connect(_draw_backdrop)
	_overlay.draw.connect(_draw_overlay)
	gui_input.connect(_on_gui_input)

func world_to_screen(wpos: Vector2) -> Vector2:
	return (wpos - cam) * zoom

func screen_to_world(spos: Vector2) -> Vector2:
	return cam + spos / zoom

func fit_view() -> void:
	if atlas_w <= 0 or atlas_h <= 0 or size.x <= 40:
		return
	zoom = clampf(minf((size.x - 64.0) / atlas_w, (size.y - 64.0) / atlas_h), 0.1, 16.0)
	cam = Vector2((atlas_w - size.x / zoom) * 0.5, (atlas_h - size.y / zoom) * 0.5)
	redraw()

func redraw() -> void:
	_sync_piece_nodes()
	queue_redraw()
	_overlay.queue_redraw()

func _set_homography_params(mat: ShaderMaterial, p: RipperModels.AtlasPiece, packed: Dictionary) -> void:
	mat.set_shader_parameter("piece_tex", p.tex)
	mat.set_shader_parameter("bbox_min", Vector2(p.bbox.position))
	mat.set_shader_parameter("bbox_size", Vector2(p.bbox.size))
	mat.set_shader_parameter("inv_h0", Vector3(p.inv_h[0], p.inv_h[1], p.inv_h[2]))
	mat.set_shader_parameter("inv_h1", Vector3(p.inv_h[3], p.inv_h[4], p.inv_h[5]))
	mat.set_shader_parameter("inv_h2", Vector3(p.inv_h[6], p.inv_h[7], p.inv_h[8]))
	mat.set_shader_parameter("flip_h", p.flip_h)
	mat.set_shader_parameter("flip_v", p.flip_v)
	mat.set_shader_parameter("use_nearest", use_nearest)
	mat.set_shader_parameter("filter_count", packed["count"])
	mat.set_shader_parameter("filter_types", packed["types"])
	mat.set_shader_parameter("filter_params", packed["params"])

func _ensure_piece_display_node(arr: Array[Control], parent: Node, idx: int, want_tex_rect: bool) -> Control:
	if idx < arr.size():
		var existing := arr[idx]
		if is_instance_valid(existing) and ((want_tex_rect and existing is TextureRect) or (not want_tex_rect and existing is ColorRect)):
			return existing
		if is_instance_valid(existing):
			if existing.get_parent():
				existing.get_parent().remove_child(existing)
			existing.queue_free()
		arr[idx] = _create_piece_display_node(want_tex_rect)
		parent.add_child(arr[idx])
		parent.move_child(arr[idx], idx)
		return arr[idx]
	var created := _create_piece_display_node(want_tex_rect)
	parent.add_child(created)
	arr.append(created)
	return created

func _create_piece_display_node(want_tex_rect: bool) -> Control:
	if want_tex_rect:
		var tr := TextureRect.new()
		tr.mouse_filter = Control.MOUSE_FILTER_IGNORE
		tr.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		tr.stretch_mode = TextureRect.STRETCH_SCALE
		tr.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		return tr
	var cr := ColorRect.new()
	cr.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var mat := ShaderMaterial.new()
	mat.shader = _shader
	cr.material = mat
	return cr

func _clear_node_array(arr: Array[Control]) -> void:
	for n in arr:
		if is_instance_valid(n):
			if n.get_parent():
				n.get_parent().remove_child(n)
			n.queue_free()
	arr.clear()

func _cleanup_global_pipeline() -> void:
	_clear_node_array(_atlas_piece_nodes)
	if _global_chain != null:
		_global_chain.cleanup()
		_global_chain = null
	if is_instance_valid(_atlas_base_vp):
		if _atlas_base_vp.get_parent():
			_atlas_base_vp.get_parent().remove_child(_atlas_base_vp)
		_atlas_base_vp.queue_free()
		_atlas_base_vp = null
	if is_instance_valid(_global_display):
		if _global_display.get_parent():
			_global_display.get_parent().remove_child(_global_display)
		_global_display.queue_free()
		_global_display = null

func _sync_piece_nodes() -> void:
	var has_global_unsharp := (
		global_filters != null
		and global_filters.has_active_type(FilterStack.FilterType.UNSHARP_MASK)
		and atlas_w > 0
		and atlas_h > 0
		and not pieces.is_empty()
	)

	# Sync per-piece GPU pipelines (only allocated for pieces that use Unsharp Mask)
	while _piece_pipelines.size() > pieces.size():
		var old_pipe = _piece_pipelines.pop_back()
		if old_pipe != null:
			old_pipe.cleanup()
	while _piece_pipelines.size() < pieces.size():
		_piece_pipelines.append(null)

	var piece_textures: Array[Texture2D] = []
	piece_textures.resize(pieces.size())

	for i in pieces.size():
		var p := pieces[i]
		var needs_piece_pipe := p.filters != null and p.filters.has_active_type(FilterStack.FilterType.UNSHARP_MASK)
		if needs_piece_pipe:
			if _piece_pipelines[i] == null:
				_piece_pipelines[i] = _PieceGpuPipeline.new(_pipeline_root, _shader, _shader_blur_h, _shader_combine_v)
			var pipe: _PieceGpuPipeline = _piece_pipelines[i]
			var trailing_global: FilterStack = null if has_global_unsharp else global_filters
			piece_textures[i] = pipe.sync(p, use_nearest, trailing_global)
		else:
			if _piece_pipelines[i] != null:
				_piece_pipelines[i].cleanup()
				_piece_pipelines[i] = null
			piece_textures[i] = null

	if not has_global_unsharp:
		_cleanup_global_pipeline()
		while _direct_nodes.size() > pieces.size():
			var old_n: Control = _direct_nodes.pop_back()
			if is_instance_valid(old_n):
				if old_n.get_parent():
					old_n.get_parent().remove_child(old_n)
				old_n.queue_free()

		for i in pieces.size():
			var p := pieces[i]
			var ptl := world_to_screen(Vector2(p.bbox.position))
			var pbr := world_to_screen(Vector2(p.bbox.end))
			var use_pipe := piece_textures[i] != null
			var node := _ensure_piece_display_node(_direct_nodes, _piece_layer, i, use_pipe)
			node.position = ptl
			node.size = pbr - ptl
			if use_pipe:
				(node as TextureRect).texture = piece_textures[i]
			else:
				var packed := FilterStack.pack_for_shader(p.filters, global_filters)
				_set_homography_params(node.material as ShaderMaterial, p, packed)
		return

	# Global Unsharp Mask active: composite all pieces into _atlas_base_vp, then run _global_chain
	_clear_node_array(_direct_nodes)

	var atlas_sz := Vector2i(maxi(1, atlas_w), maxi(1, atlas_h))
	if not is_instance_valid(_atlas_base_vp):
		_atlas_base_vp = SubViewport.new()
		_atlas_base_vp.transparent_bg = true
		_atlas_base_vp.disable_3d = true
		_atlas_base_vp.handle_input_locally = false
		_atlas_base_vp.gui_disable_input = true
		_atlas_base_vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		_atlas_base_vp.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
		_pipeline_root.add_child(_atlas_base_vp)
	if _atlas_base_vp.size != atlas_sz:
		_atlas_base_vp.size = atlas_sz

	while _atlas_piece_nodes.size() > pieces.size():
		var old_ap: Control = _atlas_piece_nodes.pop_back()
		if is_instance_valid(old_ap):
			if old_ap.get_parent():
				old_ap.get_parent().remove_child(old_ap)
			old_ap.queue_free()

	for i in pieces.size():
		var p := pieces[i]
		var use_pipe := piece_textures[i] != null
		var node := _ensure_piece_display_node(_atlas_piece_nodes, _atlas_base_vp, i, use_pipe)
		node.position = Vector2(p.bbox.position)
		node.size = Vector2(p.bbox.size)
		if use_pipe:
			(node as TextureRect).texture = piece_textures[i]
		else:
			var packed := FilterStack.pack_for_shader(p.filters, null)
			_set_homography_params(node.material as ShaderMaterial, p, packed)

	if _global_chain == null:
		_global_chain = _FilterGpuChain.new(_pipeline_root, _shader_blur_h, _shader_combine_v)
	# Keep _global_chain after _atlas_base_vp in tree order
	_pipeline_root.move_child(_atlas_base_vp, _pipeline_root.get_child_count() - 2)
	_pipeline_root.move_child(_global_chain.root, _pipeline_root.get_child_count() - 1)

	var final_tex := _global_chain.sync(
		_atlas_base_vp.get_texture(),
		atlas_sz,
		Vector2i.ZERO,
		global_filters.items,
		true
	)

	if not is_instance_valid(_global_display):
		_global_display = _create_piece_display_node(true) as TextureRect
		_piece_layer.add_child(_global_display)
	var atl_tl := world_to_screen(Vector2.ZERO)
	var atl_br := world_to_screen(Vector2(atlas_w, atlas_h))
	_global_display.position = atl_tl
	_global_display.size = atl_br - atl_tl
	_global_display.texture = final_tex

func _draw_backdrop() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.32, 0.32, 0.34))
	if atlas_w <= 0 or atlas_h <= 0:
		draw_string(ThemeDB.fallback_font, Vector2(24, 36), "Texture Atlas (Empty) — Rip a region from a source image on the right.", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(0.85, 0.85, 0.85))
		return
	var tl := world_to_screen(Vector2.ZERO)
	var br := world_to_screen(Vector2(atlas_w, atlas_h))
	draw_rect(Rect2(tl, br - tl), Color(0.75, 0.75, 0.75))

func _draw_overlay() -> void:
	if atlas_w <= 0 or atlas_h <= 0:
		return
	var tl := world_to_screen(Vector2.ZERO)
	var br := world_to_screen(Vector2(atlas_w, atlas_h))

	for i in pieces.size():
		var p := pieces[i]
		if i != selected_idx:
			for e in 4:
				_overlay.draw_line(world_to_screen(p.corners[e]), world_to_screen(p.corners[(e + 1) & 3]), Color(0.35, 0.35, 0.35, 0.5), 1.0)
		# Small "FX" badge on pieces with local modifiers
		if p.filters.active_count() > 0:
			var badge_pos := world_to_screen(Vector2(p.bbox.position)) + Vector2(4, 14)
			_overlay.draw_rect(Rect2(badge_pos - Vector2(2, 11), Vector2(22, 14)), Color(0.1, 0.55, 0.9, 0.85))
			_overlay.draw_string(ThemeDB.fallback_font, badge_pos, "FX", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, Color.WHITE)

	if tight_w != atlas_w or tight_h != atlas_h:
		var tbr := world_to_screen(Vector2(tight_w, tight_h))
		_overlay.draw_rect(Rect2(tl, tbr - tl), Color(1.0, 0.88, 0.25, 0.8), false, 1.0)
	_overlay.draw_rect(Rect2(tl, br - tl), Color(0.2, 0.2, 0.2), false, 1.5)

	if selected_idx >= 0 and selected_idx < pieces.size():
		var p := pieces[selected_idx]
		var is_persp := (tool_mode == ToolMode.PERSPECTIVE)
		var col := Color(0.95, 0.45, 0.05) if is_persp else Color(0.1, 0.55, 1.0)
		var sc := PackedVector2Array()
		for k in 4:
			sc.append(world_to_screen(p.corners[k]))
		for e in 4:
			_overlay.draw_line(sc[e], sc[(e + 1) & 3], col, 2.0)

		if not is_persp:
			var handles := _get_rotation_handle_screen(p)
			_overlay.draw_line(handles[0], handles[1], col, 1.5)
			_overlay.draw_circle(handles[1], 6.0, Color.WHITE)
			_overlay.draw_arc(handles[1], 6.0, 0, TAU, 16, col, 2.0)

		for k in 4:
			if is_persp:
				_overlay.draw_circle(sc[k], 6.0, Color.WHITE)
				_overlay.draw_arc(sc[k], 6.0, 0, TAU, 16, col, 2.0)
			else:
				_overlay.draw_rect(Rect2(sc[k] - Vector2(5, 5), Vector2(10, 10)), Color.WHITE)
				_overlay.draw_rect(Rect2(sc[k] - Vector2(5, 5), Vector2(10, 10)), col, false, 1.5)

func _get_rotation_handle_screen(p: RipperModels.AtlasPiece) -> Array[Vector2]:
	var top_mid := (p.corners[0] + p.corners[1]) * 0.5
	var edge := p.corners[1] - p.corners[0]
	var norm := Vector2(edge.y, -edge.x).normalized() if edge.length() > 1e-5 else Vector2(0, -1)
	if norm.dot(top_mid - p.center()) < 0.0:
		norm = -norm
	var base := world_to_screen(top_mid)
	return [base, base + norm * 24.0]

func _on_gui_input(ev: InputEvent) -> void:
	if ev is InputEventMouseButton:
		var mb := ev as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			if mb.pressed:
				var factor := 1.15 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else (1.0 / 1.15)
				var before := screen_to_world(mb.position)
				zoom = clampf(zoom * factor, 0.1, 32.0)
				cam = before - mb.position / zoom
				redraw()
			return
		if mb.button_index == MOUSE_BUTTON_MIDDLE or (mb.button_index == MOUSE_BUTTON_LEFT and space_held):
			if mb.pressed:
				_drag_mode = DragMode.PAN
				_drag_start_screen = mb.position
				_drag_orig_cam = cam
			else:
				_drag_mode = DragMode.NONE
			return
		if mb.button_index == MOUSE_BUTTON_LEFT:
			if not mb.pressed:
				if _drag_mode != DragMode.NONE:
					_drag_mode = DragMode.NONE
					piece_modified.emit()
				return
			if selected_idx >= 0 and selected_idx < pieces.size():
				var p := pieces[selected_idx]
				if tool_mode == ToolMode.TRANSFORM:
					var rh := _get_rotation_handle_screen(p)[1]
					if mb.position.distance_to(rh) <= 10.0:
						push_undo_requested.emit()
						_drag_mode = DragMode.ROTATE
						_drag_start_world = screen_to_world(mb.position)
						_drag_orig_piece = p.duplicate_piece()
						return
				for k in 4:
					if mb.position.distance_to(world_to_screen(p.corners[k])) <= 10.0:
						push_undo_requested.emit()
						_active_handle = k
						_drag_mode = DragMode.WARP if (tool_mode == ToolMode.PERSPECTIVE or mb.ctrl_pressed) else DragMode.SCALE
						_drag_start_world = screen_to_world(mb.position)
						_drag_orig_piece = p.duplicate_piece()
						return
			var wpos := screen_to_world(mb.position)
			var hit := -1
			for i in range(pieces.size() - 1, -1, -1):
				if Geometry2D.is_point_in_polygon(wpos, pieces[i].corners):
					hit = i
					break
			selected_idx = hit
			piece_selected.emit(hit)
			if hit >= 0:
				push_undo_requested.emit()
				_drag_mode = DragMode.MOVE
				_drag_start_screen = mb.position
				_drag_orig_piece = pieces[hit].duplicate_piece()
			redraw()

	elif ev is InputEventMouseMotion:
		var mm := ev as InputEventMouseMotion
		var w := screen_to_world(mm.position)
		cursor_moved.emit("Atlas (%d, %d)  %d%%" % [int(floor(w.x)), int(floor(w.y)), int(round(zoom * 100.0))])
		if _drag_mode == DragMode.PAN:
			cam = _drag_orig_cam - (mm.position - _drag_start_screen) / zoom
			redraw()
		elif _drag_mode == DragMode.MOVE and selected_idx >= 0:
			var delta: Vector2 = ((mm.position - _drag_start_screen) / zoom).round()
			var p := _drag_orig_piece.duplicate_piece()
			p.translate(delta)
			p.clamp_non_negative()
			pieces[selected_idx] = p
			piece_modified.emit()
		elif _drag_mode == DragMode.ROTATE and selected_idx >= 0:
			var c := _drag_orig_piece.center()
			var ang := atan2(w.y - c.y, w.x - c.x) - atan2(_drag_start_world.y - c.y, _drag_start_world.x - c.x)
			if mm.shift_pressed:
				ang = round(ang / (PI / 12.0)) * (PI / 12.0)
			var p := _drag_orig_piece.duplicate_piece()
			p.rotate_around_center(ang)
			pieces[selected_idx] = p
			piece_modified.emit()
		elif _drag_mode == DragMode.SCALE and selected_idx >= 0:
			var opp := (_active_handle + 2) & 3
			var pivot := _drag_orig_piece.corners[opp]
			var orig_d := _drag_orig_piece.corners[_active_handle] - pivot
			var cur_d := w - pivot
			var s := clampf(cur_d.dot(orig_d) / maxf(1.0, orig_d.length_squared()), 0.02, 64.0)
			var trial := PackedVector2Array()
			for i in 4:
				trial.append(Vector2(maxf(0.0, pivot.x + (_drag_orig_piece.corners[i].x - pivot.x) * s), maxf(0.0, pivot.y + (_drag_orig_piece.corners[i].y - pivot.y) * s)))
			if GeometryMath.is_convex_quad(trial):
				pieces[selected_idx].corners = trial
				pieces[selected_idx].update_cache()
				piece_modified.emit()
		elif _drag_mode == DragMode.WARP and selected_idx >= 0:
			var d := w - _drag_start_world
			if mm.shift_pressed:
				if absf(d.x) >= absf(d.y): d.y = 0.0
				else: d.x = 0.0
			var trial := _drag_orig_piece.corners.duplicate()
			trial[_active_handle] = Vector2(maxf(0.0, trial[_active_handle].x + d.x), maxf(0.0, trial[_active_handle].y + d.y))
			if GeometryMath.is_convex_quad(trial):
				pieces[selected_idx].corners = trial
				pieces[selected_idx].update_cache()
				piece_modified.emit()
