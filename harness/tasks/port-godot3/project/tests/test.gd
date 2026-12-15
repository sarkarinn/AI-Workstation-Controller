extends SceneTree

func _init() -> void:
	var script = load("res://scripts/enemy.gd")
	if script == null or not script.can_instantiate():
		print("FAIL: scripts/enemy.gd does not load in Godot 4")
		quit(1)
		return
	var e = script.new()
	var v: Vector2 = e.direction_to_velocity(Vector2(3, 4))
	if not v.is_equal_approx(Vector2(72, 96)):
		print("FAIL: direction_to_velocity((3,4)) should be (72, 96), got %s" % v)
		quit(1)
		return
	print("PASS: loads and moves")
	e.free()
	quit(0)
