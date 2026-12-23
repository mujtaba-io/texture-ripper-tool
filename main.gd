extends Control

@onready var atlas_vp: AtlasViewport = $VBox/WorkArea/Split/LeftBox/AtlasCanvas
@onready var source_vp: SourceViewport = $VBox/WorkArea/Split/RightBox/SourceCanvas
@onready var filter_panel: FilterPanel = $VBox/WorkArea/FilterPanel
@onready var source_tabs: TabBar = $VBox/WorkArea/Split/RightBox/TabRow/SourceTabs

@onready var lbl_atlas_info: Label = $VBox/StatusBar/LblAtlasInfo
@onready var lbl_modifiers: Label = $VBox/StatusBar/LblModifiers
@onready var lbl_status: Label = $VBox/StatusBar/LblStatus
@onready var lbl_cursor: Label = $VBox/StatusBar/LblCursor

enum ProjectMenuItem {
	NEW_PROJECT = 0,
	OPEN_PROJECT = 1,
	SAVE_PROJECT = 2,
	SAVE_PROJECT_AS = 3,
	OPEN_IMAGES = 4,
	EXPORT_PNG = 5
}

const IMAGE_EXTENSIONS := ["png", "jpg", "jpeg", "bmp", "tga", "webp"]
const SUPPORT_URL := "https://patreon.com/gameidea"

var sources: Array[RipperModels.SourceImage] = []
var active_source_idx := -1
var pieces: Array[RipperModels.AtlasPiece] = []
var global_filters := FilterStack.new()

var next_piece_id := 1
var selected_piece_idx := -1
var tight_w := 0
var tight_h := 0
var atlas_w := 0
var atlas_h := 0

var pot_sizing := true
var atlas_padding := 2
var inset_px := 0.0

var undo_stack: Array = []
var redo_stack: Array = []

var current_project_path := ""
var is_dirty := false
var _pending_action := ""
var _pending_path := ""
var _save_then_run_pending := false

func _ready() -> void:
	get_tree().set_auto_accept_quit(false)

	atlas_vp.pieces = pieces
	atlas_vp.global_filters = global_filters

	# Viewport & Filter Panel signals
	atlas_vp.piece_selected.connect(_on_piece_selected)
	atlas_vp.piece_modified.connect(func():
		_recompute_atlas_bounds()
		_redraw_all()
	)
	atlas_vp.push_undo_requested.connect(_push_undo)
	atlas_vp.cursor_moved.connect(func(t: String): lbl_cursor.text = t)

	source_vp.commit_polygon_requested.connect(_commit_current_polygon)
	source_vp.begin_curved_edit_requested.connect(func(c: PackedVector2Array):
		source_vp.begin_curved_edit(c)
		_set_status("Curved Mode: Drag yellow handles (Shift=symmetric, C=Auto-Curve, Enter=Rip).")
	)
	source_vp.curve_state_changed.connect(_update_ui_buttons)
	source_vp.cursor_moved.connect(func(t: String): lbl_cursor.text = t)

	filter_panel.about_to_modify.connect(_push_undo)
	filter_panel.filters_changed.connect(func():
		_mark_dirty()
		_update_modifier_annotation()
		_update_ui_buttons()
		_redraw_all()
	)

	# Project Menu
	var proj_popup: PopupMenu = $VBox/TopBar/BtnProject.get_popup()
	proj_popup.add_item("New Project  (Ctrl+N)", ProjectMenuItem.NEW_PROJECT)
	proj_popup.add_item("Open Project...  (Ctrl+Shift+O)", ProjectMenuItem.OPEN_PROJECT)
	proj_popup.add_item("Save Project  (Ctrl+S)", ProjectMenuItem.SAVE_PROJECT)
	proj_popup.add_item("Save Project As...  (Ctrl+Shift+S)", ProjectMenuItem.SAVE_PROJECT_AS)
	proj_popup.add_separator()
	proj_popup.add_item("Open Source Image(s)...  (Ctrl+O)", ProjectMenuItem.OPEN_IMAGES)
	proj_popup.add_item("Export Atlas PNG...  (Ctrl+E)", ProjectMenuItem.EXPORT_PNG)
	proj_popup.id_pressed.connect(_on_project_menu_selected)

	# Top Toolbar
	$VBox/TopBar/BtnSaveProject.pressed.connect(_save_project)
	$VBox/TopBar/BtnOpen.pressed.connect(func(): $OpenDialog.popup_centered())
	$VBox/TopBar/BtnExport.pressed.connect(_open_export_dialog)
	$VBox/TopBar/BtnMode.pressed.connect(_cycle_rip_mode)
	$VBox/TopBar/BtnAutoPersp.toggled.connect(func(on: bool):
		source_vp.auto_persp_poly = on
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/TopBar/BtnAutoCurve.pressed.connect(_trigger_auto_curve)
	$VBox/TopBar/BtnCommitCurve.pressed.connect(_commit_curved_patch)
	$VBox/TopBar/BtnPixSnap.toggled.connect(func(on: bool): source_vp.pixel_snap = on)
	$VBox/TopBar/BtnMagnet.toggled.connect(func(on: bool): source_vp.edge_magnet = on)
	$VBox/TopBar/BtnInset.pressed.connect(_cycle_inset)
	$VBox/TopBar/BtnFilter.pressed.connect(func():
		atlas_vp.use_nearest = not atlas_vp.use_nearest
		source_vp.use_nearest = atlas_vp.use_nearest
		_mark_dirty()
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/TopBar/BtnPoT.toggled.connect(func(on: bool):
		pot_sizing = on
		_mark_dirty()
		_recompute_atlas_bounds()
		_update_ui_buttons()
		_redraw_all()
	)
	$VBox/TopBar/BtnPad.pressed.connect(_cycle_padding)
	$VBox/TopBar/BtnPack.pressed.connect(_auto_pack_atlas)
	$VBox/TopBar/BtnTrim.pressed.connect(_trim_origin)
	$VBox/TopBar/BtnFiltersPanel.toggled.connect(func(on: bool): filter_panel.visible = on)
	$VBox/TopBar/BtnSupport.pressed.connect(func(): OS.shell_open(SUPPORT_URL))
	$VBox/TopBar/BtnHelp.pressed.connect(func(): $HelpDialog.popup_centered())

	# Atlas Sub-bar
	var ab := $VBox/WorkArea/Split/LeftBox/AtlasBar
	ab.get_node("BtnToolTrans").pressed.connect(func():
		atlas_vp.tool_mode = AtlasViewport.ToolMode.TRANSFORM
		_update_ui_buttons()
		_redraw_all()
	)
	ab.get_node("BtnToolPersp").pressed.connect(func():
		atlas_vp.tool_mode = AtlasViewport.ToolMode.PERSPECTIVE
		_update_ui_buttons()
		_redraw_all()
	)
	ab.get_node("BtnAutoRect").pressed.connect(_auto_rect_selected_piece)
	ab.get_node("BtnRot90").pressed.connect(func(): _rotate_selected_90(false))
	ab.get_node("BtnFlipH").pressed.connect(func():
		if selected_piece_idx >= 0:
			_push_undo()
			pieces[selected_piece_idx].flip_h = not pieces[selected_piece_idx].flip_h
			_redraw_all()
	)
	ab.get_node("BtnFlipV").pressed.connect(func():
		if selected_piece_idx >= 0:
			_push_undo()
			pieces[selected_piece_idx].flip_v = not pieces[selected_piece_idx].flip_v
			_redraw_all()
	)
	ab.get_node("BtnReset").pressed.connect(func():
		if selected_piece_idx >= 0:
			_push_undo()
			pieces[selected_piece_idx].reset_transform()
			_recompute_atlas_bounds()
			_redraw_all()
	)
	ab.get_node("BtnDelete").pressed.connect(_delete_selected_piece)

	# Tabs & Dialogs
	$VBox/WorkArea/Split/RightBox/TabRow/BtnAddTab.pressed.connect(func(): $OpenDialog.popup_centered())
	source_tabs.tab_changed.connect(_on_tab_changed)
	source_tabs.tab_close_pressed.connect(_on_tab_closed)
	$OpenDialog.files_selected.connect(func(paths: PackedStringArray):
		for p in paths:
			_import_source_image(p)
	)
	$SaveDialog.file_selected.connect(_export_atlas_png)
	$OpenProjectDialog.file_selected.connect(_load_project_from_path)
	$SaveProjectDialog.file_selected.connect(_on_save_project_dialog_selected)
	$SaveProjectDialog.canceled.connect(func():
		_save_then_run_pending = false
		_pending_action = ""
		_pending_path = ""
	)

	$UnsavedDialog.add_button("Save First", false, "save_first")
	$UnsavedDialog.confirmed.connect(_execute_pending_action)
	$UnsavedDialog.custom_action.connect(_on_unsaved_custom_action)
	$UnsavedDialog.canceled.connect(func():
		_pending_action = ""
		_pending_path = ""
		_save_then_run_pending = false
	)

	get_viewport().files_dropped.connect(_on_files_dropped)

	_sync_filter_panel_target()
	_update_ui_buttons()
	_update_window_title()

	# Support opening a .trt project passed on the command line
	for arg in OS.get_cmdline_args():
		if arg.get_extension().to_lower() == ProjectSerializer.FILE_EXTENSION and FileAccess.file_exists(arg):
			_load_project_from_path.call_deferred(arg)
			break

func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_request_action_with_unsaved_check("quit")

func _redraw_all() -> void:
	atlas_vp.redraw()
	source_vp.queue_redraw()

func _set_status(msg: String) -> void:
	lbl_status.text = msg

# ==============================================================================
# Selection & Filter Target Sync
# ==============================================================================

func _on_piece_selected(idx: int) -> void:
	selected_piece_idx = idx
	atlas_vp.selected_idx = idx
	_sync_filter_panel_target()
	_update_ui_buttons()
	_redraw_all()

func _sync_filter_panel_target() -> void:
	if selected_piece_idx >= 0 and selected_piece_idx < pieces.size():
		var p := pieces[selected_piece_idx]
		filter_panel.set_target(p.filters, "Filters: %s" % p.label)
	else:
		filter_panel.set_target(global_filters, "Filters: Entire Atlas")
	_update_modifier_annotation()

func _update_modifier_annotation() -> void:
	if selected_piece_idx >= 0 and selected_piece_idx < pieces.size():
		var p := pieces[selected_piece_idx]
		var count := p.filters.active_count()
		lbl_modifiers.text = "Piece Modifiers: %s" % p.filters.summary_text()
		lbl_modifiers.modulate = Color(0.35, 0.85, 1.0) if count > 0 else Color(0.7, 0.7, 0.7)
	else:
		var count := global_filters.active_count()
		lbl_modifiers.text = "Atlas Modifiers: %s" % global_filters.summary_text()
		lbl_modifiers.modulate = Color(1.0, 0.85, 0.35) if count > 0 else Color(0.7, 0.7, 0.7)

# ==============================================================================
# Workflow Actions
# ==============================================================================

func _import_source_image(path: String) -> void:
	var img := Image.load_from_file(path)
	if img == null or img.is_empty():
		_set_status("Failed to load image: " + path.get_file())
		return
	img.convert(Image.FORMAT_RGBA8)
	var s := RipperModels.SourceImage.new()
	s.path = path
	s.name = path.get_file()
	s.img = img
	s.tex = ImageTexture.create_from_image(img)
	sources.append(s)
	source_tabs.add_tab(s.name)
	active_source_idx = sources.size() - 1
	source_tabs.current_tab = active_source_idx
	source_vp.active_source = s
	source_vp.current_poly.clear()
	source_vp.curve_edit_active = false
	source_vp.fit_view()
	_update_ui_buttons()
	_redraw_all()
	_set_status("Loaded %s (%dx%d)" % [s.name, img.get_width(), img.get_height()])

func _trigger_auto_curve() -> void:
	if not source_vp.curve_edit_active or active_source_idx < 0:
		return
	source_vp.curve_mids = ImageProcessor.auto_fit_curve_mids(sources[active_source_idx].img, source_vp.curve_corners)
	_set_status("Auto-fitted curve handles to arch contour. Press Enter to rip.")
	_redraw_all()

func _commit_curved_patch() -> void:
	if not source_vp.curve_edit_active or active_source_idx < 0:
		return
	var ripped := ImageProcessor.extract_curved_coons(
		sources[active_source_idx].img, source_vp.curve_corners, source_vp.curve_mids, inset_px, atlas_vp.use_nearest
	)
	var ghost := PackedVector2Array()
	for e in 4:
		for s in 10:
			ghost.append(GeometryMath.eval_quad_bezier_mid(source_vp.curve_corners[e], source_vp.curve_mids[e], source_vp.curve_corners[(e + 1) & 3], float(s) / 10.0))
	source_vp.curve_edit_active = false
	_add_ripped_to_atlas(ripped, "curved perspective patch", ghost)

func _commit_current_polygon(force_auto_persp := false) -> void:
	if active_source_idx < 0 or source_vp.current_poly.size() < 3:
		return
	var src_img := sources[active_source_idx].img
	var poly := source_vp.current_poly
	var ripped: Image
	var desc := "polygon"
	if source_vp.rip_mode == SourceViewport.RipMode.QUAD_UNWARP and poly.size() == 4:
		ripped = ImageProcessor.extract_quad_unwarp(src_img, poly, inset_px, atlas_vp.use_nearest)
		desc = "unwarped quad"
	elif (force_auto_persp or source_vp.auto_persp_poly) and poly.size() >= 4:
		ripped = ImageProcessor.extract_quad_unwarp(src_img, GeometryMath.fit_auto_perspective_quad(poly), inset_px, atlas_vp.use_nearest)
		desc = "auto-rectified quad"
	else:
		ripped = ImageProcessor.extract_polygon(src_img, poly, inset_px)
	var ghost := poly.duplicate()
	source_vp.current_poly.clear()
	_add_ripped_to_atlas(ripped, desc, ghost)

func _add_ripped_to_atlas(ripped: Image, desc: String, ghost: PackedVector2Array) -> void:
	if ripped == null or ripped.is_empty() or ripped.get_width() < 1 or ripped.get_height() < 1:
		_set_status("Selection produced empty texture.")
		_update_ui_buttons()
		_redraw_all()
		return
	if active_source_idx >= 0 and ghost.size() >= 3:
		sources[active_source_idx].ripped_polys.append(ghost)
	_push_undo()

	var px := atlas_padding
	var py := atlas_padding
	if pieces.size() > 0:
		var last := pieces[pieces.size() - 1]
		var try_x := last.bbox.end.x + atlas_padding
		var target_w := maxi(atlas_w, GeometryMath.next_pow2(ripped.get_width() + atlas_padding * 2))
		if try_x + ripped.get_width() <= target_w:
			px = try_x; py = last.bbox.position.y
		else:
			px = atlas_padding; py = tight_h + atlas_padding

	var was_empty := pieces.is_empty()
	var np := RipperModels.AtlasPiece.new()
	np.id = next_piece_id
	next_piece_id += 1
	np.label = "piece_%d" % np.id
	np.img = ripped
	np.tex = ImageTexture.create_from_image(ripped)
	np.init_rect(px, py, ripped.get_width(), ripped.get_height())
	pieces.append(np)
	selected_piece_idx = pieces.size() - 1
	atlas_vp.selected_idx = selected_piece_idx
	_recompute_atlas_bounds()
	if was_empty:
		atlas_vp.fit_view()
	_sync_filter_panel_target()
	_update_ui_buttons()
	_redraw_all()
	_set_status("Ripped %s (%dx%d) -> Atlas %dx%d" % [desc, ripped.get_width(), ripped.get_height(), atlas_w, atlas_h])

func _recompute_atlas_bounds() -> void:
	if pieces.is_empty():
		tight_w = 0; tight_h = 0; atlas_w = 0; atlas_h = 0
		atlas_vp.tight_w = 0; atlas_vp.tight_h = 0; atlas_vp.atlas_w = 0; atlas_vp.atlas_h = 0
		lbl_atlas_info.text = "Atlas: Empty"
		return
	var mr := 0; var mb := 0
	for p in pieces:
		p.clamp_non_negative()
		mr = maxi(mr, p.bbox.end.x)
		mb = maxi(mb, p.bbox.end.y)
	tight_w = mr; tight_h = mb
	atlas_w = GeometryMath.next_pow2(tight_w) if pot_sizing else maxi(1, tight_w)
	atlas_h = GeometryMath.next_pow2(tight_h) if pot_sizing else maxi(1, tight_h)
	atlas_vp.tight_w = tight_w; atlas_vp.tight_h = tight_h
	atlas_vp.atlas_w = atlas_w; atlas_vp.atlas_h = atlas_h
	lbl_atlas_info.text = "Atlas: %dx%d (Tight: %dx%d | %d pcs)" % [atlas_w, atlas_h, tight_w, tight_h, pieces.size()]

func _open_export_dialog() -> void:
	if pieces.is_empty():
		return
	if not current_project_path.is_empty():
		$SaveDialog.current_dir = current_project_path.get_base_dir()
		$SaveDialog.current_file = current_project_path.get_file().get_basename() + ".png"
	else:
		$SaveDialog.current_file = "atlas.png"
	$SaveDialog.popup_centered()

func _export_atlas_png(out_path: String) -> void:
	_recompute_atlas_bounds()
	if ImageProcessor.export_atlas_png(out_path, pieces, global_filters, atlas_w, atlas_h, atlas_vp.use_nearest):
		_set_status("Exported PNG: %s (%dx%d RGBA)" % [out_path.get_file(), atlas_w, atlas_h])

# ==============================================================================
# Editable Project Save / Load / New
# ==============================================================================

func _has_saveable_project() -> bool:
	return not pieces.is_empty() or not global_filters.items.is_empty() or not current_project_path.is_empty()

func _mark_dirty() -> void:
	if not is_dirty:
		is_dirty = true
		_update_window_title()

func _update_window_title() -> void:
	if DisplayServer.get_name() == "headless":
		return
	var base := "Texture Ripper Tool"
	var dirty_mark := "*" if is_dirty else ""
	if not current_project_path.is_empty():
		DisplayServer.window_set_title("%s — %s%s" % [base, current_project_path.get_file(), dirty_mark])
	elif is_dirty and (not pieces.is_empty() or not global_filters.items.is_empty()):
		DisplayServer.window_set_title("%s — Untitled*" % base)
	else:
		DisplayServer.window_set_title(base)

func _on_project_menu_selected(id: int) -> void:
	match id:
		ProjectMenuItem.NEW_PROJECT:
			_request_action_with_unsaved_check("new")
		ProjectMenuItem.OPEN_PROJECT:
			_request_action_with_unsaved_check("open_dialog")
		ProjectMenuItem.SAVE_PROJECT:
			_save_project()
		ProjectMenuItem.SAVE_PROJECT_AS:
			_save_project_as()
		ProjectMenuItem.OPEN_IMAGES:
			$OpenDialog.popup_centered()
		ProjectMenuItem.EXPORT_PNG:
			_open_export_dialog()

func _request_action_with_unsaved_check(action: String, path: String = "") -> void:
	_pending_action = action
	_pending_path = path
	_save_then_run_pending = false
	if is_dirty and _has_saveable_project():
		$UnsavedDialog.popup_centered()
	else:
		_execute_pending_action()

func _on_unsaved_custom_action(action: StringName) -> void:
	if action == &"save_first":
		$UnsavedDialog.hide()
		if not current_project_path.is_empty():
			if _save_project_to_path(current_project_path):
				_execute_pending_action()
		else:
			_save_then_run_pending = true
			_save_project_as()

func _execute_pending_action() -> void:
	var action := _pending_action
	var path := _pending_path
	_pending_action = ""
	_pending_path = ""
	_save_then_run_pending = false
	match action:
		"new":
			_new_project()
		"open_dialog":
			if not current_project_path.is_empty():
				$OpenProjectDialog.current_dir = current_project_path.get_base_dir()
			$OpenProjectDialog.popup_centered()
		"open_path":
			_load_project_from_path(path)
		"quit":
			get_tree().quit()

func _collect_project_state() -> Dictionary:
	return {
		"pieces": pieces,
		"global_filters": global_filters,
		"next_piece_id": next_piece_id,
		"selected_piece_idx": selected_piece_idx,
		"pot_sizing": pot_sizing,
		"atlas_padding": atlas_padding,
		"use_nearest": atlas_vp.use_nearest,
		"inset_px": inset_px,
		"tool_mode": int(atlas_vp.tool_mode),
		"rip_mode": int(source_vp.rip_mode),
		"auto_persp_poly": source_vp.auto_persp_poly,
		"pixel_snap": source_vp.pixel_snap,
		"edge_magnet": source_vp.edge_magnet
	}

func _save_project() -> void:
	if not _has_saveable_project():
		_set_status("Nothing to save yet — rip at least one piece or add a filter.")
		return
	if not current_project_path.is_empty():
		_save_project_to_path(current_project_path)
	else:
		_save_project_as()

func _save_project_as() -> void:
	if not _has_saveable_project():
		_set_status("Nothing to save yet — rip at least one piece or add a filter.")
		return
	if not current_project_path.is_empty():
		$SaveProjectDialog.current_dir = current_project_path.get_base_dir()
		$SaveProjectDialog.current_file = current_project_path.get_file()
	else:
		$SaveProjectDialog.current_file = "project.%s" % ProjectSerializer.FILE_EXTENSION
	$SaveProjectDialog.popup_centered()

func _on_save_project_dialog_selected(path: String) -> void:
	var ok := _save_project_to_path(path)
	if ok and _save_then_run_pending:
		_execute_pending_action()
	elif not ok:
		_save_then_run_pending = false
		_pending_action = ""
		_pending_path = ""

func _save_project_to_path(path: String) -> bool:
	if path.get_extension().is_empty():
		path += "." + ProjectSerializer.FILE_EXTENSION
	_recompute_atlas_bounds()
	var res := ProjectSerializer.save_project(path, _collect_project_state())
	if not res["ok"]:
		_set_status("Failed to save project: %s" % res["error"])
		return false
	current_project_path = path
	is_dirty = false
	_update_ui_buttons()
	_update_window_title()
	_set_status("Saved project: %s (%d pcs)" % [path.get_file(), pieces.size()])
	return true

func _load_project_from_path(path: String) -> bool:
	var res := ProjectSerializer.load_project(path)
	if not res["ok"]:
		_set_status("Failed to open project: %s" % res["error"])
		return false

	var state: Dictionary = res["state"]
	pieces = state["pieces"]
	global_filters = state["global_filters"]
	next_piece_id = state["next_piece_id"]
	selected_piece_idx = state["selected_piece_idx"]
	pot_sizing = state["pot_sizing"]
	atlas_padding = state["atlas_padding"]
	inset_px = state["inset_px"]

	atlas_vp.pieces = pieces
	atlas_vp.global_filters = global_filters
	atlas_vp.selected_idx = selected_piece_idx
	atlas_vp.use_nearest = state["use_nearest"]
	source_vp.use_nearest = state["use_nearest"]
	atlas_vp.tool_mode = state["tool_mode"] as AtlasViewport.ToolMode

	source_vp.rip_mode = state["rip_mode"] as SourceViewport.RipMode
	source_vp.auto_persp_poly = state["auto_persp_poly"]
	source_vp.pixel_snap = state["pixel_snap"]
	source_vp.edge_magnet = state["edge_magnet"]

	# Sync toggle buttons without emitting toggled signals
	$VBox/TopBar/BtnPoT.set_pressed_no_signal(pot_sizing)
	$VBox/TopBar/BtnAutoPersp.set_pressed_no_signal(source_vp.auto_persp_poly)
	$VBox/TopBar/BtnPixSnap.set_pressed_no_signal(source_vp.pixel_snap)
	$VBox/TopBar/BtnMagnet.set_pressed_no_signal(source_vp.edge_magnet)

	undo_stack.clear()
	redo_stack.clear()
	current_project_path = path
	is_dirty = false

	_recompute_atlas_bounds()
	_sync_filter_panel_target()
	_update_ui_buttons()
	_update_window_title()
	if pieces.is_empty():
		atlas_vp.cam = Vector2(-32, -32)
		atlas_vp.zoom = 1.0
	elif atlas_vp.size.x > 40.0:
		atlas_vp.fit_view()
	else:
		atlas_vp.fit_view.call_deferred()
	_redraw_all()
	_set_status("Opened project: %s (%d pcs | Atlas %dx%d)" % [path.get_file(), pieces.size(), atlas_w, atlas_h])
	return true

func _new_project() -> void:
	pieces = []
	global_filters = FilterStack.new()
	next_piece_id = 1
	selected_piece_idx = -1
	undo_stack.clear()
	redo_stack.clear()
	current_project_path = ""
	is_dirty = false

	atlas_vp.pieces = pieces
	atlas_vp.global_filters = global_filters
	atlas_vp.selected_idx = -1
	atlas_vp.cam = Vector2(-32, -32)
	atlas_vp.zoom = 1.0

	_recompute_atlas_bounds()
	_sync_filter_panel_target()
	_update_ui_buttons()
	_update_window_title()
	_redraw_all()
	_set_status("Started new project.")

func _on_files_dropped(files: PackedStringArray) -> void:
	var project_to_open := ""
	for f in files:
		var ext := f.get_extension().to_lower()
		if ext == ProjectSerializer.FILE_EXTENSION:
			project_to_open = f
		elif ext in IMAGE_EXTENSIONS:
			_import_source_image(f)
	if not project_to_open.is_empty():
		_request_action_with_unsaved_check("open_path", project_to_open)

# ==============================================================================
# Undo / Redo, Packing & Shortcuts
# ==============================================================================

func _make_snapshot() -> Dictionary:
	var snap_pieces: Array[RipperModels.AtlasPiece] = []
	for p in pieces:
		snap_pieces.append(p.duplicate_piece())
	return {"pieces": snap_pieces, "global_filters": global_filters.duplicate_stack()}

func _restore_snapshot(snap: Dictionary) -> void:
	pieces = snap["pieces"]
	global_filters = snap["global_filters"]
	atlas_vp.pieces = pieces
	atlas_vp.global_filters = global_filters
	selected_piece_idx = mini(selected_piece_idx, pieces.size() - 1)
	atlas_vp.selected_idx = selected_piece_idx
	_recompute_atlas_bounds()
	_sync_filter_panel_target()
	_update_ui_buttons()
	_redraw_all()

func _push_undo() -> void:
	undo_stack.append(_make_snapshot())
	if undo_stack.size() > 48:
		undo_stack.pop_front()
	redo_stack.clear()
	_mark_dirty()

func _do_undo() -> void:
	if undo_stack.is_empty():
		return
	redo_stack.append(_make_snapshot())
	_restore_snapshot(undo_stack.pop_back())
	_mark_dirty()

func _do_redo() -> void:
	if redo_stack.is_empty():
		return
	undo_stack.append(_make_snapshot())
	_restore_snapshot(redo_stack.pop_back())
	_mark_dirty()

func _unhandled_key_input(ev: InputEvent) -> void:
	if ev is InputEventKey:
		var kev := ev as InputEventKey
		if kev.keycode == KEY_SPACE:
			atlas_vp.space_held = kev.pressed
			source_vp.space_held = kev.pressed
			return
		if not kev.pressed:
			return
		if kev.ctrl_pressed:
			match kev.keycode:
				KEY_N:
					_request_action_with_unsaved_check("new")
				KEY_O:
					if kev.shift_pressed:
						_request_action_with_unsaved_check("open_dialog")
					else:
						$OpenDialog.popup_centered()
				KEY_S:
					if kev.shift_pressed:
						_save_project_as()
					else:
						_save_project()
				KEY_E:
					_open_export_dialog()
				KEY_Z: _do_undo()
				KEY_Y: _do_redo()
			return
		match kev.keycode:
			KEY_ESCAPE:
				if source_vp.curve_edit_active:
					source_vp.curve_edit_active = false
					source_vp.current_poly.clear()
				elif source_vp.current_poly.size() > 0:
					source_vp.current_poly.clear()
				else:
					_on_piece_selected(-1)
				_update_ui_buttons()
				_redraw_all()
			KEY_ENTER, KEY_KP_ENTER:
				if source_vp.curve_edit_active:
					_commit_curved_patch()
				elif source_vp.current_poly.size() >= 3:
					_commit_current_polygon()
			KEY_C:
				if source_vp.curve_edit_active:
					_trigger_auto_curve()
				elif source_vp.current_poly.size() >= 4:
					source_vp.begin_curved_edit(GeometryMath.fit_auto_perspective_quad(source_vp.current_poly))
			KEY_A:
				if source_vp.current_poly.size() >= 4:
					_commit_current_polygon(true)
				elif selected_piece_idx >= 0:
					_auto_rect_selected_piece()
			KEY_W:
				atlas_vp.tool_mode = AtlasViewport.ToolMode.PERSPECTIVE if atlas_vp.tool_mode == AtlasViewport.ToolMode.TRANSFORM else AtlasViewport.ToolMode.TRANSFORM
				_update_ui_buttons()
				_redraw_all()
			KEY_R: _rotate_selected_90(kev.shift_pressed)
			KEY_P: _auto_pack_atlas()
			KEY_T: _trim_origin()
			KEY_DELETE, KEY_BACKSPACE:
				if source_vp.current_poly.size() > 0:
					source_vp.current_poly.remove_at(source_vp.current_poly.size() - 1)
					_redraw_all()
				elif selected_piece_idx >= 0:
					_delete_selected_piece()
			KEY_F:
				source_vp.fit_view()
				atlas_vp.fit_view()

func _cycle_rip_mode() -> void:
	source_vp.rip_mode = ((source_vp.rip_mode + 1) % 3) as SourceViewport.RipMode
	source_vp.current_poly.clear()
	source_vp.curve_edit_active = false
	_update_ui_buttons()
	_redraw_all()

func _cycle_inset() -> void:
	inset_px = 0.5 if inset_px == 0.0 else (1.0 if inset_px == 0.5 else (2.0 if inset_px == 1.0 else 0.0))
	_mark_dirty()
	_update_ui_buttons()

func _cycle_padding() -> void:
	atlas_padding = 2 if atlas_padding == 0 else (4 if atlas_padding == 2 else (8 if atlas_padding == 4 else 0))
	_mark_dirty()
	_update_ui_buttons()

func _auto_rect_selected_piece() -> void:
	if selected_piece_idx < 0: return
	_push_undo()
	pieces[selected_piece_idx].auto_rectify()
	_recompute_atlas_bounds()
	_redraw_all()

func _rotate_selected_90(ccw: bool) -> void:
	if selected_piece_idx < 0: return
	_push_undo()
	pieces[selected_piece_idx].rotate_around_center(-PI * 0.5 if ccw else PI * 0.5)
	_recompute_atlas_bounds()
	_redraw_all()

func _delete_selected_piece() -> void:
	if selected_piece_idx < 0: return
	_push_undo()
	pieces.remove_at(selected_piece_idx)
	_on_piece_selected(mini(selected_piece_idx, pieces.size() - 1))
	_recompute_atlas_bounds()
	_redraw_all()

func _trim_origin() -> void:
	if pieces.is_empty(): return
	var min_x := 999999; var min_y := 999999
	for p in pieces:
		min_x = mini(min_x, p.bbox.position.x)
		min_y = mini(min_y, p.bbox.position.y)
	var delta := Vector2(-(min_x - atlas_padding), -(min_y - atlas_padding))
	if delta == Vector2.ZERO: return
	_push_undo()
	for p in pieces:
		p.translate(delta)
	_recompute_atlas_bounds()
	_redraw_all()

func _auto_pack_atlas() -> void:
	if pieces.is_empty(): return
	_push_undo()
	var order: Array[int] = []
	for i in pieces.size(): order.append(i)
	order.sort_custom(func(a: int, b: int): return pieces[a].bbox.size.y > pieces[b].bbox.size.y)
	var max_pw := 0; var total_area := 0
	for p in pieces:
		max_pw = maxi(max_pw, p.bbox.size.x + atlas_padding * 2)
		total_area += (p.bbox.size.x + atlas_padding) * (p.bbox.size.y + atlas_padding)
	var cand_w := GeometryMath.next_pow2(maxi(max_pw, int(ceil(sqrt(float(total_area)) * 1.15))))
	var cx := atlas_padding; var cy := atlas_padding; var shelf_h := 0
	for idx in order:
		var p := pieces[idx]
		var pw := p.bbox.size.x; var ph := p.bbox.size.y
		if cx + pw + atlas_padding > cand_w:
			cx = atlas_padding; cy += shelf_h + atlas_padding; shelf_h = 0
		p.translate(Vector2(cx - p.bbox.position.x, cy - p.bbox.position.y))
		cx += pw + atlas_padding
		shelf_h = maxi(shelf_h, ph)
	_recompute_atlas_bounds()
	atlas_vp.fit_view()
	_redraw_all()

func _on_tab_changed(tab: int) -> void:
	active_source_idx = tab
	source_vp.active_source = sources[tab] if (tab >= 0 and tab < sources.size()) else null
	source_vp.current_poly.clear()
	source_vp.curve_edit_active = false
	source_vp.fit_view()
	_update_ui_buttons()
	_redraw_all()

func _on_tab_closed(tab: int) -> void:
	sources.remove_at(tab)
	source_tabs.remove_tab(tab)
	active_source_idx = source_tabs.current_tab if sources.size() > 0 else -1
	source_vp.active_source = sources[active_source_idx] if active_source_idx >= 0 else null
	source_vp.current_poly.clear()
	source_vp.curve_edit_active = false
	_update_ui_buttons()
	_redraw_all()

func _update_ui_buttons() -> void:
	var has_pieces := not pieces.is_empty()
	var can_save := _has_saveable_project()
	var has_sel := selected_piece_idx >= 0 and selected_piece_idx < pieces.size()
	$VBox/TopBar/BtnSaveProject.disabled = not can_save
	$VBox/TopBar/BtnExport.disabled = not has_pieces
	$VBox/TopBar/BtnPack.disabled = not has_pieces
	$VBox/TopBar/BtnTrim.disabled = not has_pieces

	var proj_popup: PopupMenu = $VBox/TopBar/BtnProject.get_popup()
	proj_popup.set_item_disabled(proj_popup.get_item_index(ProjectMenuItem.SAVE_PROJECT), not can_save)
	proj_popup.set_item_disabled(proj_popup.get_item_index(ProjectMenuItem.SAVE_PROJECT_AS), not can_save)
	proj_popup.set_item_disabled(proj_popup.get_item_index(ProjectMenuItem.EXPORT_PNG), not has_pieces)

	$VBox/TopBar/BtnMode.text = ["Rip: Poly", "Rip: Quad", "Rip: Curved"][source_vp.rip_mode]
	$VBox/TopBar/BtnAutoPersp.text = "Auto-Persp: ON" if source_vp.auto_persp_poly else "Auto-Persp: OFF"
	$VBox/TopBar/BtnAutoCurve.visible = source_vp.curve_edit_active
	$VBox/TopBar/BtnCommitCurve.visible = source_vp.curve_edit_active
	$VBox/TopBar/BtnInset.text = "Inset: %.1f" % inset_px
	$VBox/TopBar/BtnFilter.text = "Filt: Near" if atlas_vp.use_nearest else "Filt: Lin"
	$VBox/TopBar/BtnPoT.text = "PoT: ON" if pot_sizing else "PoT: Tight"
	$VBox/TopBar/BtnPad.text = "Pad: %dpx" % atlas_padding

	var ab := $VBox/WorkArea/Split/LeftBox/AtlasBar
	ab.get_node("BtnToolTrans").button_pressed = (atlas_vp.tool_mode == AtlasViewport.ToolMode.TRANSFORM)
	ab.get_node("BtnToolPersp").button_pressed = (atlas_vp.tool_mode == AtlasViewport.ToolMode.PERSPECTIVE)
	ab.get_node("BtnAutoRect").disabled = not has_sel
	ab.get_node("BtnRot90").disabled = not has_sel
	ab.get_node("BtnFlipH").disabled = not has_sel
	ab.get_node("BtnFlipV").disabled = not has_sel
	ab.get_node("BtnReset").disabled = not has_sel
	ab.get_node("BtnDelete").disabled = not has_sel
