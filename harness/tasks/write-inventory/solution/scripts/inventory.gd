extends RefCounted
class_name Inventory

signal changed

const MAX_STACK := 10
var slot_count: int
var _items: Array = []


func _init(slots: int = 4) -> void:
	slot_count = slots
	for i in slots:
		_items.append({})


func add(item: String, amount: int) -> int:
	var left := amount
	for s in _items:
		if left > 0 and not s.is_empty() and s.item == item and s.count < MAX_STACK:
			var put: int = min(MAX_STACK - s.count, left)
			s.count += put
			left -= put
	for i in slot_count:
		if left > 0 and _items[i].is_empty():
			var put: int = min(MAX_STACK, left)
			_items[i] = {"item": item, "count": put}
			left -= put
	if left != amount:
		changed.emit()
	return left


func remove(item: String, amount: int) -> bool:
	if amount <= 0 or count(item) < amount:
		return false
	var left := amount
	for i in range(slot_count - 1, -1, -1):
		var s: Dictionary = _items[i]
		if left > 0 and not s.is_empty() and s.item == item:
			var take: int = min(s.count, left)
			s.count -= take
			left -= take
			if s.count == 0:
				_items[i] = {}
	changed.emit()
	return true


func count(item: String) -> int:
	var n := 0
	for s in _items:
		if not s.is_empty() and s.item == item:
			n += s.count
	return n


func slot(i: int) -> Dictionary:
	return _items[i].duplicate()
