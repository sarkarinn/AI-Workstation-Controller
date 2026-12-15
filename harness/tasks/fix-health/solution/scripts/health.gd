extends Node
class_name Health

signal health_changed(new_value: int)
signal died

@export var max_health: int = 100
var current: int = 100


func _ready() -> void:
	current = max_health


func take_damage(amount: int) -> void:
	if current <= 0:
		return
	current = max(current - amount, 0)
	health_changed.emit(current)
	if current == 0:
		died.emit()


func heal(amount: int) -> void:
	current = min(current + amount, max_health)
	health_changed.emit(current)


func is_dead() -> bool:
	return current <= 0
