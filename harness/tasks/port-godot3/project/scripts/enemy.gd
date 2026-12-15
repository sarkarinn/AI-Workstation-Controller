extends KinematicBody2D

signal spotted_player(where)

export var speed = 120.0
export var sight_range = 300.0
onready var home = position
var velocity = Vector2.ZERO


func direction_to_velocity(dir):
	if dir == Vector2.ZERO:
		return Vector2.ZERO
	return dir.normalized() * speed


func can_see(target_pos):
	return position.distance_to(target_pos) <= sight_range


func look_for(target_pos):
	if can_see(target_pos):
		emit_signal("spotted_player", target_pos)
		return true
	return false


func _physics_process(delta):
	velocity = move_and_slide(velocity)


func pause_then_return():
	yield(get_tree().create_timer(1.0), "timeout")
	position = home
