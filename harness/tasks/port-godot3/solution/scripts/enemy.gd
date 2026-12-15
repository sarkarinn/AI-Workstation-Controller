extends CharacterBody2D

signal spotted_player(where)

@export var speed = 120.0
@export var sight_range = 300.0
@onready var home = position


func direction_to_velocity(dir):
	if dir == Vector2.ZERO:
		return Vector2.ZERO
	return dir.normalized() * speed


func can_see(target_pos):
	return position.distance_to(target_pos) <= sight_range


func look_for(target_pos):
	if can_see(target_pos):
		spotted_player.emit(target_pos)
		return true
	return false


func _physics_process(_delta):
	move_and_slide()


func pause_then_return():
	await get_tree().create_timer(1.0).timeout
	position = home
