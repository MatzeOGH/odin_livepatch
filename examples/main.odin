package livepatch_demo

// Livepatch demo: bouncing balls with a microui panel. Edit frame() (or any proc,
// color, or physics value below), and the running program changes with no restart:
//
//   - Press F5 in the window, or
//   - just save a .odin file: the watcher rebuilds on the next frame.
//
// The balls keep their positions and velocities, because that state lives in a package
// global that livepatch preserves across a patch.
//
// Each constant from TRAILS to BUILD_ERROR turns on one livepatch feature. To turn on a feature
// while the demo runs, set its constant to true and save. See README.md for what each one shows.
//
// Build the host with build_livepatch.bat (Windows) or build_livepatch.sh (Linux), then run
// demo.exe or ./demo.

import lp "../livepatch"

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import mu "vendor:microui"
import rl "vendor:raylib"

// Set one to true and save to turn on that feature. Set it to false and save to go back.
TRAILS        :: false // a layout change: Ball gets a trail, and after_patch migrates the balls
OUTLINES      :: false // a change through a stored procedure pointer
FRAME_COUNTER :: false // a @static local that does not reset on a patch
WIND          :: false // a global that a patch adds, with a slider
GRID          :: false // a procedure that a patch adds
BUILD_ERROR   :: false // the error shows in the window, and the old code keeps running

// The script that builds this demo, and that patch_start runs to rebuild it
BUILD_SCRIPT :: "build_livepatch.bat" when ODIN_OS == .Windows else "build_livepatch.sh"

// The size of the scene. The window scales it.
WIDTH   :: 720
HEIGHT  :: 720
FLOOR   :: HEIGHT - 50 // the status bar is below it
N_BALLS :: 8

// The part of the speed that a ball keeps when it hits the floor.
BOUNCE :: 0.995

Ball :: struct {
	pos, vel: rl.Vector2,
	radius:   f32,
	color:    rl.Color,
	// A struct cannot contain `when`. When TRAILS is false, the array has no elements, so
	// a change of TRAILS changes the layout.
	trail:    [24 when TRAILS else 0]rl.Vector2,
}

// The whole app state. It is on the heap behind the `state` pointer, so its layout can
// change. When it changes, after_patch copies each field into a block with the new layout.
State :: struct {
	balls:   [N_BALLS]Ball,
	bg:      rl.Color,
	gravity: f32,
	speed:   f32,
	paused:  bool,
	reloads: int,
}

state: ^State
ctx:   mu.Context

// A live asset. Change the file name to image_v2.png, patch, and the picture in the
// corner swaps. #load embeds the bytes at build time, so only new code sees new bytes.
// main never returns and keeps its old code, so the post-patch hook does the check.
image_bytes :: #load("image_v1.png")
img_tex:     rl.Texture2D
img_hash:    u32  // the hash of the loaded bytes. A global, so it survives a patch.
img_pending: []u8 // new bytes from the hook, loaded by after_patch

// The hook sets these when the layout of State changes. after_patch migrates the state.
state_old, state_new: ^runtime.Type_Info

// The first line of the last patch error, drawn on screen.
last_error: cstring

building:      bool
build_start:   time.Tick
build_seconds: f64 // of the last patch

// A proc pointer, stored once in the base build. A patch redirects draw_ball, so this
// pointer calls the newest body of draw_ball.
ball_draw: proc(b: Ball) = draw_ball

// It gets 40 on the patch that adds it, and it keeps its value after that.
when WIND {
	wind: f32 = 40
}

main :: proc() {
	rl.SetConfigFlags({.MSAA_4X_HINT})
	rl.InitWindow(WIDTH, HEIGHT, "Odin livepatch demo: edit frame(), press F5 or save")
	defer rl.CloseWindow()
	rl.SetTargetFPS(60)

	mu.init(&ctx)
	ctx.text_width  = mu.default_atlas_text_width
	ctx.text_height = mu.default_atlas_text_height

	atlas := atlas_texture()
	defer rl.UnloadTexture(atlas)

	img_tex  = load_image_texture(image_bytes)
	img_hash = hash.crc32(image_bytes)
	defer rl.UnloadTexture(img_tex)

	state = new(State)
	seed_state(state)

	// Watch this program's own source directory for saved .odin files. watch_poll only
	// reports a settled change. The build then runs on a worker thread, and the patch is
	// applied here in the main loop. A relative root is resolved against the exe.
	watcher, werr := lp.watch_start(filepath.dir(os.args[0]))
	if werr != nil {
		fmt.eprintln("watch:", werr)
	}
	defer lp.watch_stop(&watcher)

	patch_again := false // a save arrived while a patch was building

	for !rl.WindowShouldClose() {
		do_patch := rl.IsKeyPressed(.F5)
		if changed, poll_err := lp.watch_poll(&watcher); poll_err != nil {
			fmt.eprintln("watch:", poll_err)
		} else if changed {
			do_patch = true
		}

		// patch_start builds on a worker thread, so the window keeps running. patch_poll
		// applies the patch here, at the top of the frame, when the build is done. A save
		// during a build starts one more build after it. On a build error the old code
		// keeps running. (lp.patch() does the same in one call, but the window freezes
		// for the whole build.)
		if do_patch {
			if building {
				patch_again = true
			} else {
				start_patch()
			}
		}
		if finished, err := lp.patch_poll(); finished {
			after_patch(err)
			if patch_again {
				patch_again = false
				start_patch()
			}
		}

		mu_handle_input(&ctx)
		frame(state, &ctx)

		// main keeps its old code, so it must not read fields of State. After a layout
		// change, a field can be at a different offset. frame and draw_scene get new code.
		rl.BeginDrawing()
		rl.BeginMode2D({zoom = window_zoom()})
		draw_scene(state)
		mu_render(&ctx, atlas)
		rl.EndMode2D()
		rl.EndDrawing()
		free_all(context.temp_allocator)
	}
}

window_zoom :: proc() -> f32 {
	return f32(rl.GetScreenWidth()) / WIDTH
}

start_patch :: proc() {
	build_start = time.tick_now()
	if err := lp.patch_start(BUILD_SCRIPT); err != nil {
		after_patch(err)
		return
	}
	building = true
}

// Runs in the main loop after each patch. The other threads run again, so it can allocate
// and call raylib, which the hook must not do. main keeps its old code, but a patch
// redirects this proc, so its newest body runs.
after_patch :: proc(err: lp.Error) {
	defer lp.error_delete(err)
	building = false
	delete(last_error)
	last_error = nil
	if err != nil {
		fmt.eprintln("livepatch:", err)
		msg := fmt.tprint(err)
		if b, ok := err.(lp.Build_Failed); ok && b.output != "" {
			msg = b.output
		}
		first, _, _ := strings.partition(strings.trim_space(msg), "\n")
		// Without the directory, the line fits in the window
		if file_end := strings.index(first, ".odin("); file_end >= 0 {
			first = first[strings.last_index_any(first[:file_end], "/\\") + 1:]
		}
		last_error = strings.clone_to_cstring(first)
		return
	}

	if state_new != nil {
		// Uses the size from the type info. size_of(State) in old code is the old size.
		fresh, _ := mem.alloc(state_new.size, state_new.align)
		copy_fields(fresh, state_new, state, state_old)
		free(state)
		state = (^State)(fresh)
		state_old, state_new = nil, nil
	}
	state.reloads += 1
	build_seconds = time.duration_seconds(time.tick_since(build_start))

	if img_pending != nil {
		rl.UnloadTexture(img_tex)
		img_tex = load_image_texture(img_pending)
		img_pending = nil
	}
}

// Copies each field of the old value into the field with the same name in the new value.
// A new field stays zero, and a removed field is lost.
copy_fields :: proc(dst: rawptr, dst_type: ^runtime.Type_Info, src: rawptr, src_type: ^runtime.Type_Info) {
	dt := runtime.type_info_base(dst_type)
	st := runtime.type_info_base(src_type)
	#partial switch d in dt.variant {
	case ^runtime.Type_Info_Struct:
		if s, ok := st.variant.(^runtime.Type_Info_Struct); ok {
			for i in 0 ..< d.field_count {
				for j in 0 ..< s.field_count {
					if d.names[i] == s.names[j] {
						copy_fields(rawptr(uintptr(dst) + d.offsets[i]), d.types[i], rawptr(uintptr(src) + s.offsets[j]), s.types[j])
					}
				}
			}
			return
		}
	case ^runtime.Type_Info_Array:
		if s, ok := st.variant.(^runtime.Type_Info_Array); ok {
			for i in 0 ..< min(d.count, s.count) {
				copy_fields(rawptr(uintptr(dst) + uintptr(i * d.elem_size)), d.elem, rawptr(uintptr(src) + uintptr(i * s.elem_size)), s.elem)
			}
			return
		}
	}
	if dt.size == st.size {
		mem.copy(dst, src, dt.size)
	}
}

seed_state :: proc(s: ^State) {
	s.bg      = {24, 26, 33, 255}
	s.gravity = 300
	s.speed   = 1
	palette := [?]rl.Color{
		{239, 83, 80, 255}, {66, 165, 245, 255}, {102, 187, 106, 255},
		{255, 202, 40, 255}, {171, 71, 188, 255}, {38, 198, 218, 255},
	}
	for &b, i in s.balls {
		b = {}
		b.radius = 26 + f32((i * 7) % 22)
		b.pos    = {f32(60 + i * 85), f32(60 + (i * 97) % 300)}
		b.vel    = {f32(80 + (i * 17) % 160) * (i & 1 == 0 ? 1 : -1), 0}
		b.color  = palette[i % len(palette)]
	}
}

// Edit this proc and press F5 (or just save). Try: change a slider range, add a widget,
// change BOUNCE or the wall logic, or edit the colors in seed_state.
frame :: proc(s: ^State, ctx: ^mu.Context) {
	dt := rl.GetFrameTime()

	when BUILD_ERROR {
		gravity = 500
	}

	if !s.paused {
		for &b in s.balls {
			b.vel.y += s.gravity * dt
			when WIND {
				b.vel.x += wind * dt
			}
			b.pos   += b.vel * dt * s.speed

			if b.pos.x - b.radius < 0      { b.pos.x = b.radius;          b.vel.x = +abs(b.vel.x) }
			if b.pos.x + b.radius > WIDTH  { b.pos.x = WIDTH - b.radius;  b.vel.x = -abs(b.vel.x) }
			if b.pos.y + b.radius > FLOOR  { b.pos.y = FLOOR - b.radius;  b.vel.y = -abs(b.vel.y) * BOUNCE }
			if b.pos.y - b.radius < 0      { b.pos.y = b.radius;          b.vel.y = +abs(b.vel.y) }

			when TRAILS {
				copy(b.trail[1:], b.trail[:len(b.trail) - 1])
				b.trail[0] = b.pos
			}
		}
	}

	mu.begin(ctx)
	if mu.window(ctx, "Controls", {20, 20, 250, 210}) {
		mu.layout_row(ctx, {70, -1}, 0)
		mu.label(ctx, "Gravity")
		mu.slider(ctx, &s.gravity, 0, 1200)
		mu.label(ctx, "Speed")
		mu.slider(ctx, &s.speed, 0, 3)
		when WIND {
			mu.label(ctx, "Wind")
			mu.slider(ctx, &wind, -400, 400)
		}

		mu.layout_row(ctx, {-1}, 0)
		mu.checkbox(ctx, "Paused", &s.paused)
		if .SUBMIT in mu.button(ctx, "Reset positions") {
			seed_state(s)
		}

		// It starts at 0 on the patch that adds it, then does not reset on later patches.
		when FRAME_COUNTER {
			@static frames: int
			frames += 1
			mu.label(ctx, fmt.tprintf("frames: %d", frames))
		}
	}
	mu.end(ctx)
}

draw_scene :: proc(s: ^State) {
	rl.ClearBackground(s.bg)

	when GRID {
		draw_grid()
	}

	for b in s.balls {
		ball_draw(b)
	}

	if img_tex.id != 0 {
		src := rl.Rectangle{0, 0, f32(img_tex.width), f32(img_tex.height)}
		dst := rl.Rectangle{WIDTH - 140, 20, 120, 120}
		rl.DrawTexturePro(img_tex, src, dst, {0, 0}, 0, rl.WHITE)
	}

	draw_status(s)
}

draw_status :: proc(s: ^State) {
	color := rl.Color{102, 187, 106, 255}
	label := fmt.ctprintf("patch %d", s.reloads)
	switch {
	case building:
		color, label = {255, 202, 40, 255}, "compiling..."
	case last_error != nil:
		color, label = {239, 83, 80, 255}, "build error"
		rl.DrawRectangle(0, FLOOR - 40, WIDTH, 40, {60, 20, 24, 255})
		rl.DrawText(last_error, 20, FLOOR - 30, 20, rl.WHITE)
	case s.reloads > 0:
		label = fmt.ctprintf("patch %d in %.1f s", s.reloads, build_seconds)
	}
	rl.DrawRectangle(0, FLOOR, WIDTH, HEIGHT - FLOOR, {14, 15, 20, 255})
	rl.DrawCircle(28, FLOOR + 25, 8, color)
	rl.DrawText(label, 48, FLOOR + 15, 20, color)

	seconds := int(rl.GetTime())
	uptime := fmt.ctprintf("running %02d:%02d", seconds / 60, seconds % 60)
	rl.DrawText(uptime, WIDTH - 20 - rl.MeasureText(uptime, 20), FLOOR + 15, 20, {180, 190, 210, 255})
}

// draw_scene calls this through the ball_draw pointer.
draw_ball :: proc(b: Ball) {
	when TRAILS {
		for p, i in b.trail {
			if i > 0 && p != {} {
				rl.DrawCircleV(p, b.radius * f32(len(b.trail) - i) / f32(len(b.trail)), rl.Fade(b.color, 0.2))
			}
		}
	}
	rl.DrawCircleV(b.pos, b.radius, b.color)
	when OUTLINES {
		rl.DrawRing(b.pos, b.radius + 3, b.radius + 8, 0, 360, 48, rl.WHITE)
	}
}

when GRID {
	draw_grid :: proc() {
		for x := i32(0); x < WIDTH; x += 50 {
			rl.DrawLine(x, 0, x, HEIGHT, {255, 255, 255, 60})
		}
		for y := i32(0); y < HEIGHT; y += 50 {
			rl.DrawLine(0, y, WIDTH, y, {255, 255, 255, 60})
		}
	}
}

load_image_texture :: proc(png_bytes: []u8) -> rl.Texture2D {
	img := rl.LoadImageFromMemory(".png", raw_data(png_bytes), i32(len(png_bytes)))
	defer rl.UnloadImage(img)
	return rl.LoadTextureFromImage(img)
}

// A post-patch hook. livepatch finds it by the link section (no registration call) and
// runs it right after each patch is applied, while the other threads are paused. The hook
// runs the new code, so it sees the new image bytes and the new State type.
@(link_section = lp.HOOK_POST_SECTION, export)
_on_patched := proc(changed: []lp.Type_Change) {
	// `changed` lists only the types in the type table, and a type is in the table only
	// when the program uses its type info. This line puts State (and Ball) in the table.
	_ = type_info_of(State)

	if h := hash.crc32(image_bytes); h != img_hash {
		img_pending = image_bytes // the patch DLL stays loaded, so the bytes stay valid
		img_hash    = h
	}

	for c in changed {
		if c.name == "State" {
			state_old, state_new = c.old, c.new
		}
	}
}
