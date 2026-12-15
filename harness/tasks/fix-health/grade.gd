extends SceneTree

var deaths := 0
var last := -999

func _on_died() -> void:
	deaths += 1

func _on_changed(v: int) -> void:
	last = v

func _init() -> void:
	var script = load("res://scripts/health.gd")
	if script == null:
		print("FAIL: does not load")
		quit(1)
		return
	var h = script.new()
	h.max_health = 40
	h.current = 40
	h.died.connect(_on_died)
	h.health_changed.connect(_on_changed)
	h.take_damage(15)
	if h.current != 25 or last != 25:
		print("FAIL: normal damage broken")
		quit(1); return
	h.take_damage(100)
	if h.current != 0:
		print("FAIL: health went to %d, should stop at 0" % h.current)
		quit(1); return
	if last < 0:
		print("FAIL: health_changed reported a negative value")
		quit(1); return
	h.take_damage(5)
	h.take_damage(5)
	if deaths != 1:
		print("FAIL: died fired %d times" % deaths)
		quit(1); return
	if not h.is_dead():
		print("FAIL: is_dead false")
		quit(1); return
	h.free()
	print("GRADE PASS")
	quit(0)
