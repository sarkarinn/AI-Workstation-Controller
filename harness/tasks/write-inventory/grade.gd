extends SceneTree

var changes := 0

func _on_changed() -> void:
	changes += 1

func fail(msg: String) -> void:
	print("FAIL: " + msg)
	quit(1)

func _init() -> void:
	var script = load("res://scripts/inventory.gd")
	if script == null or not script.can_instantiate():
		fail("does not load"); return
	var inv = script.new(3)
	if inv.MAX_STACK != 10: fail("MAX_STACK"); return
	inv.changed.connect(_on_changed)
	if inv.add("gem", 7) != 0: fail("add gem"); return
	if inv.add("rope", 4) != 0: fail("add rope"); return
	if inv.add("gem", 5) != 0: fail("gem fill"); return
	if inv.slot(0) != {"item": "gem", "count": 10}: fail("gem should top up slot 0 first, got %s" % inv.slot(0)); return
	if inv.slot(1) != {"item": "rope", "count": 4}: fail("rope in slot 1"); return
	if inv.slot(2) != {"item": "gem", "count": 2}: fail("overflow gem to slot 2, got %s" % inv.slot(2)); return
	if inv.add("gem", 25) != 17: fail("should return 17 that did not fit"); return
	if inv.count("gem") != 20: fail("gem count 20, got %d" % inv.count("gem")); return
	if inv.add("stone", 1) != 1: fail("full inventory should reject stone"); return
	var before := changes
	if inv.remove("rope", 5): fail("removing more than held must fail"); return
	if inv.count("rope") != 4: fail("failed remove must change nothing"); return
	if changes != before: fail("failed remove must not emit changed"); return
	if not inv.remove("gem", 12): fail("remove 12 gems"); return
	if inv.slot(2) != {}: fail("slot 2 should be empty after removing from the back, got %s" % inv.slot(2)); return
	if inv.slot(0) != {"item": "gem", "count": 8}: fail("slot 0 should have 8 left, got %s" % inv.slot(0)); return
	if inv.slot(1) != {"item": "rope", "count": 4}: fail("rope untouched"); return
	if changes != 5: fail("changed should fire once per real change (expected 5, got %d)" % changes); return
	print("GRADE PASS")
	quit(0)
