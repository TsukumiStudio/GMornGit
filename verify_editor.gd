@tool
extends "plugin.gd"


var _restarted := false

func _restart() -> void:
	_restarted = true

func _enter_tree() -> void:
	var settings := EditorInterface.get_editor_settings()
	settings.set_setting("interface/editor/behavior/import_resources_when_unfocused", false)
	settings.set_setting("interface/editor/behavior/save_on_focus_loss", false)
	super()
	_verify_refresh.call_deferred()


func _verify_refresh() -> void:
	var filesystem := EditorInterface.get_resource_filesystem()
	await get_tree().process_frame
	while filesystem.is_scanning():
		await get_tree().process_frame
	var settings := EditorInterface.get_editor_settings()
	assert(not settings.get_setting("interface/editor/behavior/import_resources_when_unfocused") and not settings.get_setting("interface/editor/behavior/save_on_focus_loss"), "既定で個人設定を書き換えた")
	assert(not _refresh.is_processing(), "ヘッドレスで要求を監視した")
	EditorInterface.open_scene_from_path("res://verify_scene.tscn")
	if not await _check_request("verify-saved", "updated"):
		get_tree().quit(1)
		return
	_refresh.git_busy = true
	if not await _check_request("verify-busy", "blocked"):
		get_tree().quit(1)
		return
	_refresh.git_busy = false
	EditorInterface.mark_scene_as_unsaved()
	# ヘッドレスにはポップアップを中央に置く画面がない。
	get_tree().root.gui_embed_subwindows = true
	get_tree().root.size = Vector2i(1280, 720)
	for ok: bool in [true, false]:
		_refresh.git_busy = true
		_confirmed = _unsaved_names()
		var undo := get_undo_redo()
		var node := EditorInterface.get_edited_scene_root()
		undo.create_action("確認後の編集")
		undo.add_do_property(node, "process_priority", node.process_priority + 1)
		undo.add_undo_property(node, "process_priority", node.process_priority)
		undo.commit_action()
		_finish({"ok": ok, "message": "検査", "changed": ["verify_scene.tscn"], "discard": []})
		if not ok:
			_dialogs[0].hide()
			await get_tree().process_frame
		assert(not _restarted and _dialogs.size() == 1 and _dialogs[0].dialog_text.contains("verify_scene.tscn"), "確認後に同じシーンを編集したのに破棄を聞き直さない")
		_dialogs[0].get_cancel_button().pressed.emit()
		await get_tree().process_frame
		assert(not _restarted and not _refresh.git_busy and not _unsaved_names().is_empty(), "開き直しを取り消すと未保存の編集が消えるか再読込が戻らない")
	if not await _check_request("verify-dirty", "blocked"):
		get_tree().quit(1)
		return
	print("GMORN EXPLICIT REFRESH VERIFY: PASS")
	get_tree().quit(0)


func _check_request(id: String, expected: String) -> bool:
	var file := FileAccess.open(_refresh.REQUEST, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(id)
	file.close()
	if id == "verify-saved":
		await get_tree().create_timer(0.7).timeout
		assert(FileAccess.file_exists(_refresh.REQUEST), "ヘッドレスのEditorが外部の要求を消費した")
	_refresh.poll_request()
	for frame in 300:
		var response: Variant = JSON.parse_string(FileAccess.get_file_as_string(_refresh.RESULT)) if FileAccess.file_exists(_refresh.RESULT) else null
		if response is Dictionary and response.get("id") == id:
			if response.get("status") == expected and not FileAccess.file_exists(_refresh.REQUEST):
				return true
			break
		await get_tree().process_frame
	push_error("応答が「%s」になりません: %s" % [expected, id])
	return false
