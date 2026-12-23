class_name ProjectSerializer
extends RefCounted

const FORMAT_ID := "texture_ripper_project"
const FORMAT_VERSION := 1
const FILE_EXTENSION := "trt"
const MANIFEST_ENTRY := "project.json"

static func save_project(path: String, state: Dictionary) -> Dictionary:
	if path.is_empty():
		return {"ok": false, "error": "Project path is empty."}
	var abs_path := ProjectSettings.globalize_path(path)

	var pieces: Array = state.get("pieces", [])
	var global_filters: FilterStack = state.get("global_filters", null)

	var tmp_path := abs_path + ".tmp"
	var zip := ZIPPacker.new()
	var err := zip.open(tmp_path, ZIPPacker.APPEND_CREATE)
	if err != OK:
		return {"ok": false, "error": "Could not open file for writing (error %d)." % err}

	var pieces_meta: Array = []
	for i in pieces.size():
		var p: RipperModels.AtlasPiece = pieces[i]
		if p == null or p.img == null or p.img.is_empty():
			zip.close()
			_remove_file_quiet(tmp_path)
			return {"ok": false, "error": "Atlas piece %d has missing image data." % i}

		var png_bytes := p.img.save_png_to_buffer()
		if png_bytes.is_empty():
			zip.close()
			_remove_file_quiet(tmp_path)
			return {"ok": false, "error": "Failed to encode PNG for piece '%s'." % p.label}

		var entry_path := "pieces/%d.png" % i
		err = _write_zip_entry(zip, entry_path, png_bytes)
		if err != OK:
			zip.close()
			_remove_file_quiet(tmp_path)
			return {"ok": false, "error": "Failed to write piece image '%s' (error %d)." % [entry_path, err]}

		pieces_meta.append(p.to_dict(entry_path))

	var manifest := {
		"format": FORMAT_ID,
		"format_version": FORMAT_VERSION,
		"app_version": str(ProjectSettings.get_setting("application/config/version", "1.0")),
		"atlas": {
			"next_piece_id": int(state.get("next_piece_id", 1)),
			"selected_piece_idx": int(state.get("selected_piece_idx", -1)),
			"pot_sizing": bool(state.get("pot_sizing", true)),
			"atlas_padding": int(state.get("atlas_padding", 2)),
			"use_nearest": bool(state.get("use_nearest", false)),
			"inset_px": float(state.get("inset_px", 0.0)),
			"tool_mode": int(state.get("tool_mode", 0))
		},
		"editor": {
			"rip_mode": int(state.get("rip_mode", 0)),
			"auto_persp_poly": bool(state.get("auto_persp_poly", false)),
			"pixel_snap": bool(state.get("pixel_snap", true)),
			"edge_magnet": bool(state.get("edge_magnet", false))
		},
		"global_filters": global_filters.to_array() if global_filters != null else [],
		"pieces": pieces_meta
	}

	var json_bytes := JSON.stringify(manifest, "\t").to_utf8_buffer()
	err = _write_zip_entry(zip, MANIFEST_ENTRY, json_bytes)
	if err != OK:
		zip.close()
		_remove_file_quiet(tmp_path)
		return {"ok": false, "error": "Failed to write project manifest (error %d)." % err}

	err = zip.close()
	if err != OK:
		_remove_file_quiet(tmp_path)
		return {"ok": false, "error": "Failed to finalize project archive (error %d)." % err}

	if FileAccess.file_exists(abs_path):
		var rm_err := DirAccess.remove_absolute(abs_path)
		if rm_err != OK:
			_remove_file_quiet(tmp_path)
			return {"ok": false, "error": "Could not overwrite existing project file (error %d)." % rm_err}

	var mv_err := DirAccess.rename_absolute(tmp_path, abs_path)
	if mv_err != OK:
		_remove_file_quiet(tmp_path)
		return {"ok": false, "error": "Could not move temporary project file into place (error %d)." % mv_err}

	return {"ok": true, "error": ""}

static func load_project(path: String) -> Dictionary:
	if path.is_empty():
		return {"ok": false, "error": "Project file path is empty.", "state": {}}
	var abs_path := ProjectSettings.globalize_path(path)
	if not FileAccess.file_exists(abs_path):
		return {"ok": false, "error": "Project file does not exist.", "state": {}}

	var zip := ZIPReader.new()
	var err := zip.open(abs_path)
	if err != OK:
		return {"ok": false, "error": "Could not open project file (not a valid .trt archive).", "state": {}}

	if not zip.file_exists(MANIFEST_ENTRY):
		zip.close()
		return {"ok": false, "error": "Invalid project file: missing %s." % MANIFEST_ENTRY, "state": {}}

	var manifest_bytes := zip.read_file(MANIFEST_ENTRY)
	var manifest_text := manifest_bytes.get_string_from_utf8()
	var json := JSON.new()
	if json.parse(manifest_text) != OK or not (json.data is Dictionary):
		zip.close()
		return {"ok": false, "error": "Invalid project file: corrupted manifest JSON.", "state": {}}

	var manifest: Dictionary = json.data
	if str(manifest.get("format", "")) != FORMAT_ID:
		zip.close()
		return {"ok": false, "error": "Unrecognized project file format.", "state": {}}

	var version := int(manifest.get("format_version", 0))
	if version < 1 or version > FORMAT_VERSION:
		zip.close()
		return {"ok": false, "error": "Unsupported project format version %d." % version, "state": {}}

	var loaded_pieces: Array[RipperModels.AtlasPiece] = []
	var max_piece_id := 0
	var raw_pieces = manifest.get("pieces", [])
	if raw_pieces is Array:
		for i in raw_pieces.size():
			var entry = raw_pieces[i]
			if not (entry is Dictionary):
				continue
			var img_entry := str(entry.get("image", ""))
			if img_entry.is_empty() or not zip.file_exists(img_entry):
				zip.close()
				return {"ok": false, "error": "Missing piece texture '%s' in project archive." % img_entry, "state": {}}
			var png_bytes := zip.read_file(img_entry)
			var img := Image.new()
			if img.load_png_from_buffer(png_bytes) != OK or img.is_empty():
				zip.close()
				return {"ok": false, "error": "Failed to decode piece texture '%s'." % img_entry, "state": {}}
			if img.get_format() != Image.FORMAT_RGBA8:
				img.convert(Image.FORMAT_RGBA8)

			var piece := RipperModels.AtlasPiece.from_dict(entry, img)
			if piece.id <= 0:
				piece.id = max_piece_id + 1
			max_piece_id = maxi(max_piece_id, piece.id)
			loaded_pieces.append(piece)

	zip.close()

	var raw_global = manifest.get("global_filters", [])
	var global_filters := FilterStack.from_array(raw_global) if raw_global is Array else FilterStack.new()

	var atlas_cfg: Dictionary = manifest.get("atlas", {}) if manifest.get("atlas") is Dictionary else {}
	var editor_cfg: Dictionary = manifest.get("editor", {}) if manifest.get("editor") is Dictionary else {}

	var next_id := maxi(int(atlas_cfg.get("next_piece_id", 1)), max_piece_id + 1)
	var sel_idx := int(atlas_cfg.get("selected_piece_idx", -1))
	if sel_idx < -1 or sel_idx >= loaded_pieces.size():
		sel_idx = -1

	var state := {
		"pieces": loaded_pieces,
		"global_filters": global_filters,
		"next_piece_id": next_id,
		"selected_piece_idx": sel_idx,
		"pot_sizing": bool(atlas_cfg.get("pot_sizing", true)),
		"atlas_padding": maxi(0, int(atlas_cfg.get("atlas_padding", 2))),
		"use_nearest": bool(atlas_cfg.get("use_nearest", false)),
		"inset_px": maxf(0.0, float(atlas_cfg.get("inset_px", 0.0))),
		"tool_mode": clampi(int(atlas_cfg.get("tool_mode", 0)), 0, 1),
		"rip_mode": clampi(int(editor_cfg.get("rip_mode", 0)), 0, 2),
		"auto_persp_poly": bool(editor_cfg.get("auto_persp_poly", false)),
		"pixel_snap": bool(editor_cfg.get("pixel_snap", true)),
		"edge_magnet": bool(editor_cfg.get("edge_magnet", false))
	}

	return {"ok": true, "error": "", "state": state}

static func _write_zip_entry(zip: ZIPPacker, entry_path: String, data: PackedByteArray) -> Error:
	var err := zip.start_file(entry_path)
	if err != OK:
		return err
	err = zip.write_file(data)
	if err != OK:
		return err
	return zip.close_file()

static func _remove_file_quiet(path: String) -> void:
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
