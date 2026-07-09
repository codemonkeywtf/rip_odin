package main

import rl "vendor:raylib"
import "core:fmt"
import "core:math/rand"
import "core:strings"

temp_cstring :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

SCREEN_WIDTH  :: 800
SCREEN_HEIGHT :: 800

// NOTE on coordinates (critical for visual layout):
// The original geng/ugli code used a Camera2d where Y=0 is at the *bottom* (Y increases upward),
// like traditional math coordinates in many game engines.
//   - Player starts at PLAYER_START_Y ≈152 (near bottom of world, just below tombs)
//   - Tombs at y=200 (above player in world, small ~10px visual gap after rendering)
//   - Skeletons init y=320..770 (higher in world, "above" the player)
//   - When marching "down" toward player: y -= dy (decreasing world y)
//   - Bolt shoots "up": y += BOLT_SPEED (increasing world y toward skels)
//   - Score drawn at y=770 (near top of world)
//   - "if sk.y < player.y" means the skeleton has passed the player toward the bottom.
// All logic, AABBs, movement, reset conditions, etc. are in this world space.
// Raylib default: Y=0 at TOP, increasing downward.
// We keep the *entire* game state + update + collisions in the original world coords (behavior identical).
// Only drawing converts Y for the bottom-anchor positions and text:
//   screen_y = SCREEN_HEIGHT - world_y
// This results in the correct visual: player + tombs near bottom, skeletons near top marching down,
// bolt flying up the screen, SCORE text near top.

world_to_screen_bottom_anchor :: proc(world_y: f32) -> f32 {
	return SCREEN_HEIGHT - world_y
}

// Constants from original
BOLT_SPEED :: 400.0
// MARCH_SPEED not directly used, speed computed dynamically

// Sprite rects for crossbow.png (64x64, 32x32 per cell) per actual art layout:
// Top-left (0,0): empty crossbow (string across) -- body when !has_bolt (after fired)
// To the right (32,0): crossbow with V string -- body when has_bolt; arrow graphic drawn on top of it
// Below left (0,32): the bolt / arrow sprite -- the projectile graphic that flies when shot
CROSSBOW_UNLOADED_RECT :: rl.Rectangle{ 0,  0, 32, 32}  // empty crossbow for body !has_bolt
CROSSBOW_LOADED_RECT   :: rl.Rectangle{32,  0, 32, 32}  // V crossbow for body has_bolt
CROSSBOW_BOLT_RECT     :: rl.Rectangle{ 0, 32, 32, 32}  // bolt/arrow projectile graphic

// Tombstone draw scale (uniform)
TOMBSTONE_SCALE :: f32(68)
TOMBSTONE_SIZE  :: f32(32)

// Skeleton draw scale
SKELETON_SCALE :: f32(60)
SKELETON_SIZE  :: f32(32)

// Crossbow draw scale
CROSSBOW_SCALE :: f32(58)

// Desired visual: crossbow body just below the tombstones (max ~10px gap between
// top of crossbow and bottom of tombstone). Tomb world y=200 is the bottom anchor
// of the tombs. This compensates for any effective height/anchor differences vs
// the original geng rendering so it matches the itch.io version.
PLAYER_START_Y :: 200.0 - 10.0 - CROSSBOW_SCALE  // ≈ 152

// Tuned offsets (after removing screen +12 hack). These position the bolt graphic relative to logical pos
// and aabb for visual match. Original had 25; now lower for our drawing (bottom anchor + Y flip).
BOLT_GRAPHIC_Y_OFFSET :: 18.0   // for draw: graphic appears this much higher in world than logical bolt_flight_pos
BOLT_COLLISION_Y_OFFSET :: 13.0 // for aabb: bolt hitbox starts this much higher than logical; tuned to hit when visual overlaps skel

BONE_SPEED :: 250.0
MAX_ACTIVE_BONES :: 5
BONE_WIDTH :: 4.0
BONE_HEIGHT :: 12.0
BONE_THROW_INTERVAL_MIN :: 0.5
BONE_THROW_INTERVAL_MAX :: 1.5
SKELETON_COLUMN_THRESHOLD :: 25.0  // x distance to consider same column for "directly above"

BOLT_HIT_WIDTH :: 8.0
BOLT_HIT_HEIGHT :: 30.0
BOLT_HIT_Y_OFFSET :: 3.0  // from graphic y for the hit aabb, to cover more of the bolt for aggressive collision

LevelEndReason :: enum u8 {
	None,
	WaveCleared,       // all skeletons killed (success for this wave)
	PlayerTouched,     // a skeleton aabb collided with player
	SkeletonsAdvanced, // a skeleton.position.y < player.position.y (passed the line)
}

GameState :: enum u8 {
	Demo,
	Playing,
	GameOver,
}

// Per-tombstone for destructible pixel erosion (like Space Invaders barriers)
Tomb :: struct {
	pos: rl.Vector2,
	img: rl.Image,
	tex: rl.Texture2D,
}

Player :: struct {
	position:      rl.Vector2,
	has_bolt:      bool,
	bolt_flight_pos: rl.Vector2,
	lives:         int,
}

Skeleton :: struct {
	size:      rl.Vector2,
	position:  rl.Vector2,
	dead:      bool,
	can_throw: bool, // unused in original logic
	frame:     [4]f32,
}

Bone :: struct {
	position: rl.Vector2, // world center of the bone rect
}

Game :: struct {
	// tombstones:     Tombstone,
	tombs:          [4]Tomb,  // destructible versions with per-instance images/textures
	player:         Player,
	skeletons:      [dynamic]Skeleton,
	skeleton_cell:  int,
	animation_time: f32,
	speed:          f32,
	score:          int,
	dx:             f32,
	dy:             f32,
	fade_in_out:    f32,
	fx:             f32,
	game_over:      bool,
	wait:           f32,
	collision_player: bool,
	level_end_reason: LevelEndReason,
	quit_requested:   bool,
	bones:            [dynamic]Bone,
	next_bone_throw:  f32,
	respawn_pending:  bool,
	last_extra_milestone: int,
	state:            GameState,
	inactivity_timer: f32,
	high_score:       int,

	// Assets
	crossbow_tex: rl.Texture2D,
	skeleton_tex: rl.Texture2D,
	bg_tex:       rl.Texture2D,
	skeleton_img: rl.Image,
	font:         rl.Font,
}

// Initialize destructible tombstones with their own Images and Textures for pixel erosion
init_tombs :: proc() -> [4]Tomb {
	positions := [4]rl.Vector2{
		{100, 200},
		{270, 200},
		{440, 200},
		{610, 200},
	}
	base := rl.LoadImage("assets/tombstone.png")
	defer rl.UnloadImage(base)

	tombs: [4]Tomb
	for i in 0..<4 {
		tombs[i].pos = positions[i]
		tombs[i].img = rl.ImageCopy(base)
		tombs[i].tex = rl.LoadTextureFromImage(tombs[i].img)
		rl.SetTextureFilter(tombs[i].tex, .POINT)
	}
	return tombs
}

init_player :: proc() -> Player {
	return Player{
		// Tuned (using PLAYER_START_Y) so crossbow is visually just below the tombstones
		// (~10px gap) as seen in the original itch.io version. This is a Space Invaders-style
		// graveyard: player/crossbow near bottom, tombs as obstacles above it, skeletons
		// marching down (decreasing world y) from higher up, shooting bolts upward.
		position = {100, PLAYER_START_Y},
		bolt_flight_pos = {0, 0},
		has_bolt = true,
		lives = 3,
	}
}

init_skeletons :: proc() -> [dynamic]Skeleton {
	skeletons := make([dynamic]Skeleton, 0, 64)
	for x := 125; x < 675; x += 50 {
		for y := 320; y < 770; y += 90 {
			append(&skeletons, Skeleton{
				size = {40, 40},
				position = {f32(x), f32(y)},
				dead = false,
				can_throw = false,
				frame = {0.0, 0.25, 0.50, 0.75},
			})
		}
	}
	return skeletons
}

// full reset for "Play Again"
reset_game :: proc(g: ^Game) {
	g.player = init_player()
	g.skeletons = init_skeletons()
	g.tombs = init_tombs()  // restore pristine images/textures (full reset erases damage)
	g.score = 0
	g.wait = 0.0
	g.collision_player = false
	g.level_end_reason = .None
	g.game_over = false
	g.dx = 10.0
	g.dy = 10.0
	g.speed = 3.0
	g.animation_time = 0.0
	g.skeleton_cell = 0
	g.fade_in_out = 1.0
	g.fx = 0.2
	g.quit_requested = false
	delete(g.bones)
	g.bones = make([dynamic]Bone, 0, 8)
	g.next_bone_throw = 1.0
	g.respawn_pending = false
	g.last_extra_milestone = 0
	g.state = .Playing
	g.inactivity_timer = 0
	// high_score not reset
}

load_texture_pixel :: proc(path: cstring) -> rl.Texture2D {
	tex := rl.LoadTexture(path)
	rl.SetTextureFilter(tex, .POINT) // nearest / pixel art like original "pixelate"
	return tex
}

load_font :: proc(path: cstring, base_size: i32) -> rl.Font {
	// Use LoadFontEx for control over size; Lacquer is a vector font so bilinear filter is appropriate (no pixelate postprocess in original for font)
	font := rl.LoadFontEx(path, base_size, nil, 0)
	if font.texture.id != 0 {
		rl.SetTextureFilter(font.texture, .BILINEAR)
	} else {
		font = rl.GetFontDefault()
	}
	return font
}

game_init :: proc() -> Game {
	g := Game{
		tombs          = init_tombs(),
		player         = init_player(),
		skeletons      = init_skeletons(),
		skeleton_cell  = 0,
		animation_time = 0.0,
		speed          = 3.0,
		score          = 0,
		dx             = 7.0,  // slightly slower march for more manageable difficulty
		dy             = 10.0,
		fade_in_out    = 1.0,
		fx             = 0.2,
		game_over      = false,
		wait           = 0.0,
		collision_player = false,
		level_end_reason = .None,
		quit_requested   = false,
		bones            = make([dynamic]Bone, 0, 8),
		next_bone_throw  = 1.0,
		respawn_pending  = false,
		last_extra_milestone = 0,
		state            = .Demo,
		inactivity_timer = 0,
		high_score       = 5000,
	}

	// Load assets - paths relative to cwd (run from project root)
	g.crossbow_tex  = load_texture_pixel("assets/crossbow.png")
	g.skeleton_tex  = load_texture_pixel("assets/skeleton.png")
	g.bg_tex        = load_texture_pixel("assets/rip_bg1.png")
	g.skeleton_img  = rl.LoadImage("assets/skeleton.png")
	g.font          = load_font("assets/font/Lacquer-Regular.ttf", 64)

	return g
}

game_cleanup :: proc(g: ^Game) {
	rl.UnloadTexture(g.crossbow_tex)
	rl.UnloadTexture(g.skeleton_tex)
	rl.UnloadTexture(g.bg_tex)
	rl.UnloadImage(g.skeleton_img)
	rl.UnloadFont(g.font)
	for &t in g.tombs {
		rl.UnloadTexture(t.tex)
		rl.UnloadImage(t.img)
	}
	delete(g.skeletons)
}

draw_score :: proc(g: ^Game, world_pos: rl.Vector2) {
	score_str := temp_cstring("SCORE: ")
	num_str   := temp_cstring(fmt.tprintf("%d", g.score))

	// world_pos is in original coords (Y=0 bottom, high Y = top of screen).
	// Flip Y for raylib so score appears near the top.
	screen_y_label := world_to_screen_bottom_anchor(world_pos.y)
	screen_y_num   := world_to_screen_bottom_anchor(world_pos.y + 5)

	// Label
	rl.DrawTextEx(
		g.font,
		score_str,
		{world_pos.x, screen_y_label},
		18,
		0,
		rl.Color{204, 0, 0, 255}, // ~0.8 red
	)
	// Number, closer and larger
	rl.DrawTextEx(
		g.font,
		num_str,
		{world_pos.x + 75, screen_y_num},
		24,
		0,
		rl.RED,
	)
}

draw_game_over :: proc(g: ^Game, fade: f32) {
	text := "G A M E  O V E R"
	ctext := temp_cstring(text)
	// Moved up towards center, larger font
	text_width := rl.MeasureTextEx(g.font, ctext, 48, 0).x
	world_pos := rl.Vector2{400 - text_width/2, 480 }
	screen_pos := rl.Vector2{world_pos.x, world_to_screen_bottom_anchor(world_pos.y)}
	alpha := u8(max(0, min(255, int(fade * 255))))
	rl.DrawTextEx(
		g.font,
		ctext,
		screen_pos,
		48,
		0,
		rl.Color{255, 0, 0, alpha},
	)
}

draw_background :: proc(g: ^Game) {
	// Draw full-screen background (rip_bg1). Original used camera + textured quad
	// unit scaled 400 at (400,400). We draw it covering the screen in pixel space
	// (background is not world-dependent). Use POINT filter (already set on load).
	rl.DrawTexturePro(
		g.bg_tex,
		rl.Rectangle{0, 0, f32(g.bg_tex.width), f32(g.bg_tex.height)},
		rl.Rectangle{0, 0, SCREEN_WIDTH, SCREEN_HEIGHT},
		{0, 0},
		0,
		rl.WHITE,
	)
}

draw_skeletons :: proc(g: ^Game) {
	for sk in g.skeletons {
		if sk.dead { continue }
		frame_idx := g.skeleton_cell
		src := rl.Rectangle{f32(frame_idx) * 32, 0, 32, 32}
		// Position is world-space bottom-anchor (Y=0 at bottom, per original geng).
		// Convert only for drawing (raylib Y=0 top).
		dest_h := SKELETON_SCALE
		dest_w := SKELETON_SCALE
		anchor_screen_y := world_to_screen_bottom_anchor(sk.position.y)
		draw_y := anchor_screen_y - dest_h
		dest := rl.Rectangle{sk.position.x, draw_y, dest_w, dest_h}
		rl.DrawTexturePro(g.skeleton_tex, src, dest, {0, 0}, 0, rl.WHITE)
	}
}

draw_tombstones :: proc(g: ^Game) {
	for &tomb in g.tombs {
		src := rl.Rectangle{0, 0, TOMBSTONE_SIZE, TOMBSTONE_SIZE}
		dest_h := TOMBSTONE_SCALE
		dest_w := TOMBSTONE_SCALE
		// World bottom-anchor Y → raylib screen (flip so low world Y appears near bottom of window)
		anchor_screen_y := world_to_screen_bottom_anchor(tomb.pos.y)
		draw_y := anchor_screen_y - dest_h
		dest := rl.Rectangle{tomb.pos.x, draw_y, dest_w, dest_h}
		rl.DrawTexturePro(tomb.tex, src, dest, {0, 0}, 0, rl.WHITE)
	}
}

draw_player :: proc(g: ^Game, world_pos: rl.Vector2, src: rl.Rectangle) {
	dest_h := CROSSBOW_SCALE
	dest_w := CROSSBOW_SCALE
	// world_pos.y is the bottom anchor in original world coords (Y increasing up from bottom)
	anchor_screen_y := world_to_screen_bottom_anchor(world_pos.y)
	draw_y := anchor_screen_y - dest_h
	dest := rl.Rectangle{world_pos.x, draw_y, dest_w, dest_h}
	rl.DrawTexturePro(g.crossbow_tex, src, dest, {0, 0}, 0, rl.WHITE)
}

draw_bolt :: proc(g: ^Game, world_pos: rl.Vector2, src: rl.Rectangle) {
	// Clean (no +12 screen hack): world_pos passed is the positioned anchor for the *graphic draw* (caller added BOLT_GRAPHIC_Y_OFFSET to the logical base).
	// aabb and flight use the logical bolt_flight_pos (base); graphic is drawn higher.
	dest_h := CROSSBOW_SCALE
	dest_w := CROSSBOW_SCALE
	anchor_screen_y := world_to_screen_bottom_anchor(world_pos.y)
	draw_y := anchor_screen_y - dest_h
	dest := rl.Rectangle{world_pos.x, draw_y, dest_w, dest_h}
	rl.DrawTexturePro(g.crossbow_tex, src, dest, {0, 0}, 0, rl.WHITE)
}

// Pixel-accurate hit test for bolt vs a specific tomb's image.
// Probes points along the thin bolt rect against the tomb's solid pixels.
// This is more reliable for thin/fast objects than coarse pixel sampling.
tomb_bolt_pixel_hit :: proc(tomb: ^Tomb, bolt_aabb: rl.Rectangle) -> bool {
	scale := TOMBSTONE_SCALE / TOMBSTONE_SIZE
	// Sample several points along the bolt's vertical line (at its center x)
	bolt_center_x := bolt_aabb.x + bolt_aabb.width * 0.5
	num_samples := 8
	step := bolt_aabb.height / f32(num_samples)
	for i in 0..<num_samples {
		sample_y := bolt_aabb.y + step * f32(i) + step*0.5
		// map sample world point to tomb local pixel
		local_px := int( (bolt_center_x - tomb.pos.x) / scale )
		local_py := int( (tomb.pos.y + TOMBSTONE_SCALE - sample_y) / scale )
		if local_px < 0 || local_px >= int(TOMBSTONE_SIZE) || local_py < 0 || local_py >= int(TOMBSTONE_SIZE) {
			continue
		}
		p := (^ [4]u8)( uintptr(tomb.img.data) + uintptr( (local_py * int(tomb.img.width) + local_px) * 4 ) )
		if p[3] > 128 {
			return true
		}
	}
	return false
}

// Erode/damage the tomb image at the bolt's collision point (erases pixels like Space Invaders)
tomb_damage_at_bolt :: proc(tomb: ^Tomb, bolt_aabb: rl.Rectangle) {
	scale := TOMBSTONE_SCALE / TOMBSTONE_SIZE

	// Hit point near the top of the bolt rect (leading edge as it flies up)
	hit_wx := bolt_aabb.x + bolt_aabb.width * 0.5
	hit_wy := bolt_aabb.y + bolt_aabb.height * 0.8

	local_px := int( (hit_wx - tomb.pos.x) / scale )
	local_py := int( (tomb.pos.y + TOMBSTONE_SCALE - hit_wy) / scale )

	// Vertical-ish erosion to simulate bolt impact (tall thin hole)
	// Tune radius and shape as desired
	for dy := -2; dy <= 5; dy += 1 {   // more in the direction of travel
		for dx := -2; dx <= 2; dx += 1 {
			if f32(dx*dx) + (f32(dy)*0.7)*(f32(dy)*0.7) > 6 { continue }  // slightly oval
			px := local_px + dx
			py := local_py + dy
			if px >= 0 && px < int(TOMBSTONE_SIZE) && py >= 0 && py < int(TOMBSTONE_SIZE) {
				p := (^ [4]u8)( uintptr(tomb.img.data) + uintptr( (py * int(tomb.img.width) + px) * 4 ) )
				p[3] = 0  // transparent = erased
			}
		}
	}
	rl.UpdateTexture(tomb.tex, tomb.img.data)
}

// Pixel-accurate tip-of-bolt vs current skeleton frame.
// Samples points near the leading (top) edge of the bolt graphic against the skeleton's solid pixels in the current animation frame.
skeleton_bolt_pixel_hit :: proc(g: ^Game, sk: ^Skeleton, bolt_graphic_rect: rl.Rectangle) -> bool {
	cell := g.skeleton_cell
	frame_x := cell * 32
	scale := SKELETON_SCALE / SKELETON_SIZE

	// Sample along the bolt graphic, with a small radius around each sample point
	// for larger contact area (more aggressive collisions, easier to hit)
	bolt_center_x := bolt_graphic_rect.x + bolt_graphic_rect.width * 0.5
	num_samples := 8
	step := bolt_graphic_rect.height / f32(num_samples)
	contact_radius := 1  // check +/-1 pixel around sample for forgiveness
	for i in 0..<num_samples {
		s := 0.4 + f32(i) * 0.075  // cover more of the bolt from ~40% to top
		sample_wy := bolt_graphic_rect.y + bolt_graphic_rect.height * s
		local_px := int( (bolt_center_x - sk.position.x) / scale )
		local_py := int( (sk.position.y + SKELETON_SCALE - sample_wy) / scale )
		for dy := -contact_radius; dy <= contact_radius; dy += 1 {
			for dx := -contact_radius; dx <= contact_radius; dx += 1 {
				px := local_px + dx
				py := local_py + dy
				if px < 0 || px >= 32 || py < 0 || py >= 32 { continue }
				img_x := frame_x + px
				img_y := py
				p := (^ [4]u8)( uintptr(g.skeleton_img.data) + uintptr( (img_y * int(g.skeleton_img.width) + img_x) * 4 ) )
				if p[3] > 128 {
					return true
				}
			}
		}
	}
	return false
}

get_skeleton_speed_factor :: proc(num_skeletons: int) -> f32 {
	// Matches original: as number of skeletons shrinks, speed increases ( (144 - n/3) %21 +2 )
	// This way fewer = generally faster movement and animation.
	return f32( ((144 - (num_skeletons / 3)) % 21) + 2 )
}

update_game :: proc(g: ^Game, dt: f32) {
	if g.state == .GameOver {
		if g.fade_in_out <= 0.3 {
			g.fx = 0.4
		}
		if g.fade_in_out >= 1.0 {
			g.fx = -0.4
		}
		g.fade_in_out += dt * g.fx

		g.inactivity_timer += dt
		if rl.IsKeyPressed(rl.KeyboardKey.Y) {
			reset_game(g)
			g.state = .Playing
			g.inactivity_timer = 0
			return
		} else if rl.IsKeyPressed(rl.KeyboardKey.N) {
			g.quit_requested = true
			return
		}
		if g.inactivity_timer > 15 {
			g.state = .Demo
			g.inactivity_timer = 0
			// reset sim for demo
			g.skeletons = init_skeletons()
			g.player.position = {100, PLAYER_START_Y}
			g.player.has_bolt = true
			g.player.bolt_flight_pos = {0, 0}
			delete(g.bones)
			g.bones = make([dynamic]Bone, 0, 8)
			g.level_end_reason = .None
			g.collision_player = false
			g.wait = 0
			g.game_over = false
			return
		}
		return // freeze during game over prompt
	}

	if g.state == .Demo {
		if rl.IsKeyPressed(rl.KeyboardKey.SPACE) {
			reset_game(g)
			g.state = .Playing
			g.inactivity_timer = 0
			return
		}
		// demo runs enemies in background + simple auto pilot so it visibly "plays"
		if !g.collision_player {
			// auto fire as often as possible
			if g.player.has_bolt {
				g.player.has_bolt = false
				g.player.bolt_flight_pos = g.player.position
			}
			// slow patrol left <-> right (time-based, no extra state)
			t := f32(rl.GetTime())
			phase := i32(t) % 6
			if phase < 3 {
				g.player.position.x = 150 + f32(phase) * 90
			} else {
				g.player.position.x = 420 - f32(phase-3) * 90
			}
			if g.player.position.x < 50 { g.player.position.x = 50 }
			if g.player.position.x > 700 { g.player.position.x = 700 }
		}
	}

	// Player horizontal move (only if not in collision state)
	if g.state == .Playing && !g.collision_player {
		if rl.IsKeyDown(rl.KeyboardKey.A) || rl.IsKeyDown(rl.KeyboardKey.LEFT) {
			g.player.position.x -= dt * 200.0
			if g.player.position.x < 0 {
				g.player.position.x = 0
			}
		}
		if rl.IsKeyDown(rl.KeyboardKey.D) || rl.IsKeyDown(rl.KeyboardKey.RIGHT) {
			g.player.position.x += dt * 200.0
			if g.player.position.x > 726 {
				g.player.position.x = 726
			}
		}
	}

	// Enemy animation
	num_alive := len(g.skeletons)
	speed_factor := get_skeleton_speed_factor(num_alive)
	g.speed = speed_factor
	g.animation_time += dt * g.speed
	g.skeleton_cell = int(g.animation_time) % 4

	// Enemy march direction logic (wall bounce + drop)
	for sk in g.skeletons {
		if !sk.dead {
			if sk.position.x < -22 {
				g.dx = -10
				g.dy = 10
				break
			} else {
				g.dy = 0
			}
			if sk.position.x > 728 {
				g.dx = 10
				g.dy = 10
				break
			} else {
				g.dy = 0
			}
		}
	}

	// Bolt flight (moved before collisions so that hit checks use the updated bolt position for this frame.
	// This helps sync logical pos with visual at the current speed; collision aabb also adjusted higher.)
	if !g.player.has_bolt {
		g.player.bolt_flight_pos.y += BOLT_SPEED * dt
	}

	if g.player.bolt_flight_pos.y > 810 {
		g.player.has_bolt = true
	}

	// Bolt vs tombstones (reloads bolt) - pixel level, focused on tip of the bolt graphic
	if !g.player.has_bolt {
		// Use the *drawn graphic* position for collision (base + graphic offset)
		// so we collide with where the bolt actually looks like it's flying.
		bolt_graphic_y := g.player.bolt_flight_pos.y + BOLT_GRAPHIC_Y_OFFSET
		bolt_center_x := g.player.bolt_flight_pos.x + CROSSBOW_SCALE * 0.5
		bolt_aabb := rl.Rectangle{
			bolt_center_x - BOLT_HIT_WIDTH/2,
			bolt_graphic_y + BOLT_HIT_Y_OFFSET,
			BOLT_HIT_WIDTH,
			BOLT_HIT_HEIGHT,
		}
		for &tomb in g.tombs {
			// Tight broad-phase rect matching drawn size exactly
			tomb_broad := rl.Rectangle{
				tomb.pos.x,
				tomb.pos.y,
				TOMBSTONE_SCALE,
				TOMBSTONE_SCALE,
			}
			if rl.CheckCollisionRecs(tomb_broad, bolt_aabb) {
				if tomb_bolt_pixel_hit(&tomb, bolt_aabb) {
					g.player.has_bolt = true
					tomb_damage_at_bolt(&tomb, bolt_aabb)
					break
				}
			}
		}
	}

	// Collisions + death
	// Note: original rebuilds slice inside loop with break; we do similar but safe
	i := 0
	for i < len(g.skeletons) {
		sk := &g.skeletons[i]
		if sk.dead {
			i += 1
			continue
		}

		player_aabb := rl.Rectangle{
			g.player.position.x - 10,
			g.player.position.y,           // start at bottom of crossbow (lowest position)
			58,
			CROSSBOW_SCALE + 10,           // full visual height of crossbow + margin
			                               // so first contact triggers at top of the crossbow image
			                               // (skeletons vs crossbow collision on first touch at top;
			                               // the sk.y < player.y advanced condition triggers later near bottom)
		}

		// Use graphic position for bolt (consistent with draw and tomb collisions)
		bolt_graphic_y := g.player.bolt_flight_pos.y + BOLT_GRAPHIC_Y_OFFSET
		bolt_center_x := g.player.bolt_flight_pos.x + CROSSBOW_SCALE * 0.5
		bolt_aabb := rl.Rectangle{
			bolt_center_x - BOLT_HIT_WIDTH/2,
			bolt_graphic_y + BOLT_HIT_Y_OFFSET,
			BOLT_HIT_WIDTH,
			BOLT_HIT_HEIGHT,
		}
		sk_aabb := rl.Rectangle{
			sk.position.x + 4,
			sk.position.y + 4,  // less inset for larger target area (more aggressive bolt-skel collisions)
			32,
			32,  // closer to full drawn size for larger contact
		}

		hit_bolt := rl.CheckCollisionRecs(sk_aabb, bolt_aabb) && !g.player.has_bolt
		hit_player := rl.CheckCollisionRecs(sk_aabb, player_aabb)

		if hit_bolt {
			// Pixel-level check focused on the tip/leading edge of the bolt graphic
			bolt_graphic_rect := rl.Rectangle{
				g.player.bolt_flight_pos.x,
				bolt_graphic_y,
				CROSSBOW_SCALE,
				CROSSBOW_SCALE,
			}
			if skeleton_bolt_pixel_hit(g, sk, bolt_graphic_rect) {
				g.player.has_bolt = true
				sk.dead = true
				g.score += 100
				// award extra lives on milestones
				for {
					next_m := 0
					if g.last_extra_milestone < 5000 && g.score >= 5000 {
						next_m = 5000
					} else if g.last_extra_milestone < 10000 && g.score >= 10000 {
						next_m = 10000
					} else if g.last_extra_milestone < 50000 && g.score >= 50000 {
						next_m = 50000
					} else if g.last_extra_milestone < 100000 && g.score >= 100000 {
						next_m = 100000
					} else if g.last_extra_milestone >= 100000 {
						next_m = g.last_extra_milestone + 100000
						if g.score < next_m {
							next_m = 0
						}
					}
					if next_m > 0 {
						g.player.lives += 1
						g.last_extra_milestone = next_m
					} else {
						break
					}
				}
				// remove dead (rebuild like original)
				new_s := make([dynamic]Skeleton, 0, len(g.skeletons))
				for s in g.skeletons {
					if !s.dead { append(&new_s, s) }
				}
				delete(g.skeletons)
				g.skeletons = new_s
				break
			}
		}

		if hit_player {
			if g.level_end_reason == .None {
				g.level_end_reason = .PlayerTouched
			}
			g.collision_player = true
			g.wait += dt
			if g.wait > 3.0 {
				g.wait = 3.0
				// life loss handled after loops; keep collision_player as set
				break
			}
			i += 1
			continue
		} else if sk.position.y < g.player.position.y {
			if g.level_end_reason == .None {
				g.level_end_reason = .SkeletonsAdvanced
			}
			g.collision_player = true
			g.wait += dt
			if g.wait > 3.0 {
				g.wait = 3.0
				// life loss handled after loops; keep collision_player as set
				break
			}
		}
		i += 1
	} // end for skels

	// March movement (only if not colliding this frame)
	if !g.collision_player {
		d_time := dt * get_skeleton_speed_factor(len(g.skeletons))
		for &sk in g.skeletons {
			sk.position.y -= g.dy
			sk.position.x -= g.dx * d_time
		}
	}

	// Wave clear -> respawn after delay (success state)
	if len(g.skeletons) == 0 {
		if g.level_end_reason == .None {
			g.level_end_reason = .WaveCleared
		}
		g.wait += dt
		if g.wait > 3.0 {
			g.wait = 0.0
			g.dx = 10.0
			g.dy = 0.0
			// Only auto-start new wave on cleared; invasion cases set game_over above
			if g.level_end_reason == .WaveCleared {
				g.level_end_reason = .None // reset for next wave
				g.skeletons = init_skeletons()
				delete(g.bones)
				g.bones = make([dynamic]Bone, 0, 8)
				g.next_bone_throw = 1.0
			}
		}
	}

	// Enemy bone throwing (paused during invasion freeze to reduce frustration)
	if len(g.bones) < MAX_ACTIVE_BONES {
		g.next_bone_throw -= dt
		if g.next_bone_throw <= 0 {
			// eligible = lowest (smallest y, closest to player) in their column
			eligible := make([dynamic]int, 0, len(g.skeletons))
			defer delete(eligible)
			for i in 0..<len(g.skeletons) {
				sk := &g.skeletons[i]
				if sk.dead { continue }
				can_throw := true
				for j in 0..<len(g.skeletons) {
					other := &g.skeletons[j]
					if other.dead { continue }
					if other.position.y < sk.position.y && abs(other.position.x - sk.position.x) < SKELETON_COLUMN_THRESHOLD {
						can_throw = false
						break
					}
				}
				if can_throw {
					append(&eligible, i)
				}
			}
			if len(eligible) > 0 {
				pick := eligible[ rand.int_max(len(eligible)) ]
				sk := g.skeletons[pick]
				// throw from middle of skeleton
				bone := Bone{ position = {sk.position.x, sk.position.y + 20} }
				append(&g.bones, bone)
			}
			num := len(g.skeletons)
			if num < 1 { num = 1 }
			// Ramp frequency: as skels shrink, throws become much more frequent (almost constant when one left, since no random selection variance)
			base := 2.5 * f32(num) / 60.0
			g.next_bone_throw = max(0.25, base) + rand.float32() * 0.4  // when n=1: ~0.25-0.65s constant fire; when many: 2.5s+ rare
		}
	}

	// Move bones and check collisions (tombstones and player)
	for i := len(g.bones)-1; i >= 0; i -= 1 {
		bone := &g.bones[i]
		bone.position.y -= BONE_SPEED * dt

		if bone.position.y < 0 {
			g.bones[i] = g.bones[len(g.bones)-1]
			pop(&g.bones)
			continue
		}

		bone_rect := rl.Rectangle{
			bone.position.x - BONE_WIDTH/2,
			bone.position.y - BONE_HEIGHT/2,
			BONE_WIDTH,
			BONE_HEIGHT,
		}

		// vs tombstones - damage like bolts
		hit_tomb := false
		for &tomb in g.tombs {
			tomb_broad := rl.Rectangle{
				tomb.pos.x,
				tomb.pos.y,
				TOMBSTONE_SCALE,
				TOMBSTONE_SCALE,
			}
			if rl.CheckCollisionRecs(tomb_broad, bone_rect) {
				if tomb_bolt_pixel_hit(&tomb, bone_rect) {
					tomb_damage_at_bolt(&tomb, bone_rect)
					hit_tomb = true
					break
				}
			}
		}
		if hit_tomb {
			g.bones[i] = g.bones[len(g.bones)-1]
			pop(&g.bones)
			continue
		}

		// vs player - direct hit kills
		player_aabb := rl.Rectangle{
			g.player.position.x - 10,
			g.player.position.y,
			58,
			CROSSBOW_SCALE + 10,
		}
		if g.state == .Playing {
		if rl.CheckCollisionRecs(player_aabb, bone_rect) {
			if g.level_end_reason == .None {
				g.level_end_reason = .PlayerTouched
			}
			g.collision_player = true
			g.wait = 3.0  // trigger life loss handling
			g.bones[i] = g.bones[len(g.bones)-1]
			pop(&g.bones)
			continue
		}
		}
	}

	// Common life loss handler for invasions and bone hits
	if g.collision_player && g.wait >= 3.0 && (g.level_end_reason == .PlayerTouched || g.level_end_reason == .SkeletonsAdvanced) {
		if g.state == .Playing {
			g.player.lives -= 1
			if g.player.lives <= 0 {
				if g.score > g.high_score {
					g.high_score = g.score
				}
				g.game_over = true
				g.state = .GameOver
				g.inactivity_timer = 0
				delete(g.bones)
				g.bones = make([dynamic]Bone, 0, 8)
				g.player.has_bolt = false
				g.player.bolt_flight_pos.y = -100
				g.collision_player = false
				g.wait = 0
				g.level_end_reason = .None
				g.respawn_pending = false
			} else {
				g.respawn_pending = true
				g.collision_player = true
				g.wait = 0
				g.level_end_reason = .None
				// DO NOT reset skels here.
				// Skels only reset on wave clear (all killed) or full new game.
				// bones stay until clear for respawn; flying bolt not erased
			}
		} else if g.state == .Demo {
			// Demo "death": auto-respawn the crossbow without losing lives or ending demo
			g.respawn_pending = true
			g.collision_player = true
			g.wait = 0
			g.level_end_reason = .None
		}
	}

	// Respawn player for new life when area clear of bones
	if g.respawn_pending && g.state != .GameOver {
		start_x : f32 = 100
		start_y : f32 = PLAYER_START_Y
		can_respawn := true
		for bone in g.bones {
			if abs(bone.position.x - start_x) < 40 && bone.position.y > start_y {
				can_respawn = false
				break
			}
		}
		if can_respawn {
			g.player.position = {start_x, start_y}
			// has_bolt and bolt_flight_pos left as-is: if bolt was in flight, it is not erased/snapped
			g.respawn_pending = false
			g.collision_player = false
			g.dx = 10.0
			g.dy = 10.0
		}
	}

	// Shooting input (use IsKeyPressed for edge like original KeyDown event)
	if g.state == .Playing {
	if rl.IsKeyPressed(rl.KeyboardKey.SPACE) || rl.IsKeyPressed(rl.KeyboardKey.W) || rl.IsKeyPressed(rl.KeyboardKey.UP) {
		if g.player.has_bolt && !g.collision_player {
			g.player.has_bolt = false
			g.player.bolt_flight_pos = g.player.position // start bolt from current player pos (both x/y)
		}
	}
	}
}

draw_game :: proc(g: ^Game) {
	rl.ClearBackground(rl.BLACK)

	// Sync bolt pos for attached state (when has_bolt, the "arrow" graphic stays attached to the crossbow body).
	// We explicitly choose rects here so the crossbow body (loaded/unloaded) ALWAYS stays at player.position
	// and the bolt/arrow graphic (BOLT_RECT) ALWAYS follows the projectile_world_pos (which moves when !has_bolt).
	// For the attached projectile graphic (the arrow/bolt), we must use the *current* player position
	// (after this frame's x movement) so the arrow doesn't lag behind the crossbow body when moving left/right.
	// y offset positions the bolt graphic to sit on the loaded crossbow (V shape); x matches body.
	// The field is kept in sync for firing start position and other logic.
	projectile_world_pos := g.player.bolt_flight_pos
	if g.player.has_bolt {
		g.player.bolt_flight_pos = g.player.position
		projectile_world_pos = g.player.position
	}
	projectile_world_pos.y += BOLT_GRAPHIC_Y_OFFSET  // always add for graphic (matches original draw_bolt logic, but tuned down after removing screen +12 hack)

	draw_background(g)
	draw_score(g, {400, 770})

	// high score top right (use world 770 convention so it appears at top after flip, like draw_score)
	high_str := temp_cstring(fmt.tprintf("HIGH SCORE: %d", g.high_score))
	high_screen_y := world_to_screen_bottom_anchor(770)
	rl.DrawTextEx(g.font, high_str, {550, high_screen_y}, 14, 0, rl.Color{200, 200, 200, 255})

	// lives top left using small unloaded crossbow sprites
	for i in 0..<g.player.lives {
		lives_x := 10.0 + f32(i) * 20
		pos := rl.Vector2{lives_x, 770}
		small_scale := f32(16)
		anchor_screen_y := world_to_screen_bottom_anchor(pos.y)
		draw_y := anchor_screen_y - small_scale
		dest := rl.Rectangle{pos.x, draw_y, small_scale, small_scale}
		rl.DrawTexturePro(g.crossbow_tex, CROSSBOW_UNLOADED_RECT, dest, {0, 0}, 0, rl.WHITE)
	}
	draw_skeletons(g)
	draw_tombstones(g)

	// Draw bones as small solid white rectangles
	for bone in g.bones {
		// bone.position is center in world (Y up from bottom)
		bone_world_bottom := bone.position.y - BONE_HEIGHT/2
		bone_world_top := bone.position.y + BONE_HEIGHT/2
		screen_x := bone.position.x - BONE_WIDTH/2
		screen_y_top := world_to_screen_bottom_anchor(bone_world_top)
		rl.DrawRectangle(
			i32(screen_x),
			i32(screen_y_top),
			i32(BONE_WIDTH),
			i32(BONE_HEIGHT),
			rl.WHITE,
		)
	}

	if g.state == .Demo {
		// red prompt in demo mode
		prompt := "PRESS SPACE TO START"
		ctext := temp_cstring(prompt)
		ts := rl.MeasureTextEx(g.font, ctext, 28, 0)
		pos := rl.Vector2{400 - ts.x/2, 520}
		rl.DrawTextEx(g.font, ctext, pos, 28, 0, rl.RED)
	}

	// Body (crossbow) graphic
	if g.state == .GameOver {
		// leave crossbow empty on game over
		draw_player(g, g.player.position, CROSSBOW_UNLOADED_RECT)
	} else {
		draw_player(g, g.player.position, CROSSBOW_LOADED_RECT if g.player.has_bolt else CROSSBOW_UNLOADED_RECT)
		// Projectile graphic: always the BOLT_RECT (the arrow), at the (possibly offset) projectile pos.
		draw_bolt(g, projectile_world_pos, CROSSBOW_BOLT_RECT)
	}

	if g.state == .GameOver {
		draw_game_over(g, g.fade_in_out)

		// "Play Again" prompt (shown during game over)
		prompt := "Play Again?  Y / N"
		ctext := temp_cstring(prompt)
		ts := rl.MeasureTextEx(g.font, ctext, 20, 0)
		pos := rl.Vector2{400 - ts.x/2, 460}
		rl.DrawTextEx(g.font, ctext, pos, 20, 0, rl.Color{255, 200, 0, 255})  // yellowish for visibility
	}

	// Debug / minimal HUD
	rl.DrawFPS(10, 10)
}

main :: proc() {
	rl.SetConfigFlags({.VSYNC_HINT})
	rl.InitWindow(SCREEN_WIDTH, SCREEN_HEIGHT, "RIP")
	defer rl.CloseWindow()

	rl.SetTargetFPS(60)

	g := game_init()
	defer game_cleanup(&g)

	for !rl.WindowShouldClose() {
		dt := f32(rl.GetFrameTime())

		update_game(&g, dt)

		if g.quit_requested {
			break
		}

		rl.BeginDrawing()
		draw_game(&g)
		rl.EndDrawing()
	}
}
