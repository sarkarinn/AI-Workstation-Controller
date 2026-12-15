extends SceneTree

var seen = null

func _on_spotted(where) -> void:
	seen = where

func _init() -> void:
	var script = load("res://scripts/enemy.gd")
	if script == null or not script.can_instantiate():
		print("FAIL: does not load"); quit(1); return
	var e = script.new()
	if not (e is CharacterBody2D):
		print("FAIL: should extend CharacterBody2D"); quit(1); return
	var exported := []
	for p in e.get_property_list():
		if p.usage & PROPERTY_USAGE_SCRIPT_VARIABLE and p.usage & PROPERTY_USAGE_EDITOR:
			exported.append(p.name)
	if not ("speed" in exported and "sight_range" in exported):
		print("FAIL: speed and sight_range must stay exported, got %s" % [exported]); quit(1); return
	if e.direction_to_velocity(Vector2.ZERO) != Vector2.ZERO:
		print("FAIL: zero direction"); quit(1); return
	if not e.direction_to_velocity(Vector2(0, -2)).is_equal_approx(Vector2(0, -120)):
		print("FAIL: direction_to_velocity"); quit(1); return
	e.spotted_player.connect(_on_spotted)
	e.position = Vector2.ZERO
	if not e.look_for(Vector2(100, 0)) or seen != Vector2(100, 0):
		print("FAIL: look_for should emit spotted_player"); quit(1); return
	if e.look_for(Vector2(1000, 0)):
		print("FAIL: look_for out of range"); quit(1); return
	if not e.has_method("pause_then_return") or not e.has_method("_physics_process"):
		print("FAIL: functions removed"); quit(1); return
	var src: String = script.source_code
	if src.find("yield(") != -1 or src.find("await") == -1:
		print("FAIL: pause_then_return should use await instead of yield"); quit(1); return
	e.free()
	print("GRADE PASS")
	quit(0)
