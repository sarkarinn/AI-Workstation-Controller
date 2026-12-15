extends SceneTree
# Visible tests: run with run_tests.

func _init() -> void:
	var script = load("res://scripts/health.gd")
	if script == null:
		print("FAIL: scripts/health.gd does not load (parse error?)")
		quit(1)
		return
	var h = script.new()
	h.max_health = 50
	h.current = 50
	h.take_damage(20)
	if h.current != 30:
		print("FAIL: after 20 damage from 50, health should be 30, got %d" % h.current)
		quit(1)
		return
	h.heal(100)
	if h.current != 50:
		print("FAIL: healing should stop at max_health")
		quit(1)
		return
	print("PASS: basic damage and healing")
	h.free()
	quit(0)
