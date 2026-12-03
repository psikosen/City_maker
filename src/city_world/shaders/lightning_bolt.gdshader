shader_type spatial;
render_mode blend_add, depth_draw_never, cull_disabled, unshaded, fog_disabled;

// 3D Procedural Electric Lightning Strike & Corona Flare Shader
// Inspired by Le Lu's Godot 4 3D Electric Lightning VFX workflow (C5g3Zdvitg4):
// - Crossed-plane (X-section) 3D trunk & forked secondary branches + cloud/impact flare quads
// - Multi-octave gradient FBM UV distortion + high-speed downward UV panning for crackling plasma
// - Smoothstep + inverse-distance bright white-violet core & electric cyan-blue outer corona
// - Stepped-leader downward propagation, multi-pulse return-stroke flicker, and spark droplets
// COLOR encoding:
//   COLOR.r = part_type (0.0 = main trunk, 0.5 = forked branch, 1.0 = cloud/ground flare disc)
//   COLOR.g = normalized distance along bolt/branch (0.0 = top origin -> 1.0 = tip)
//   COLOR.b = width/intensity weight (1.0 = trunk, 0.35..0.65 = branch)
//   COLOR.a = per-branch random phase seed

uniform vec3 core_color : source_color = vec3(1.0, 0.98, 1.0);
uniform vec3 arc_color : source_color = vec3(0.32, 0.58, 1.0);
uniform vec3 violet_tint : source_color = vec3(0.58, 0.34, 1.0);
uniform float strike_progress : hint_range(0.0, 1.0) = 1.0;
uniform float strike_intensity : hint_range(0.0, 2.5) = 1.0;
uniform float strike_seed = 1.37;
uniform float emission_boost = 16.0;

varying vec4 v_col;

vec2 hash22(vec2 p) {
	p = vec2(dot(p, vec2(127.1, 311.7)), dot(p, vec2(269.5, 183.3)));
	return -1.0 + 2.0 * fract(sin(p) * 43758.5453123);
}

float hash21(vec2 p) {
	p = fract(p * vec2(234.34, 435.345));
	p += dot(p, p + 34.23);
	return fract(p.x * p.y);
}

float grad_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(dot(hash22(i + vec2(0.0, 0.0)), f - vec2(0.0, 0.0)),
			dot(hash22(i + vec2(1.0, 0.0)), f - vec2(1.0, 0.0)), u.x),
		mix(dot(hash22(i + vec2(0.0, 1.0)), f - vec2(0.0, 1.0)),
			dot(hash22(i + vec2(1.0, 1.0)), f - vec2(1.0, 1.0)), u.x),
		u.y
	);
}

float fbm_lightning(vec2 p) {
	float v = 0.0;
	float amp = 0.52;
	for (int i = 0; i < 6; i++) {
		v += amp * grad_noise(p);
		p = p * 2.12 + vec2(13.7, -7.3);
		amp *= 0.52;
	}
	return v;
}

void vertex() {
	v_col = COLOR;
	// Billboard flare quads (COLOR.r > 0.85) toward camera while keeping bolt ribbons 3D world-oriented
	if (COLOR.r > 0.85) {
		vec3 flare_center = (MODEL_MATRIX * vec4(0.0, UV2.y, 0.0, 1.0)).xyz;
		// UV2.x packs flare radius in meters, UV2.y packs local y height of the flare
		vec3 cam_r = normalize((INV_VIEW_MATRIX * vec4(1.0, 0.0, 0.0, 0.0)).xyz);
		vec3 cam_u = normalize((INV_VIEW_MATRIX * vec4(0.0, 1.0, 0.0, 0.0)).xyz);
		vec2 quad_xy = UV * 2.0 - 1.0;
		float rad = max(1.0, UV2.x);
		vec3 wp = flare_center + (cam_r * quad_xy.x + cam_u * quad_xy.y) * rad;
		VERTEX = transpose(mat3(MODEL_MATRIX)) * (wp - MODEL_MATRIX[3].xyz);
	} else {
		// Subtle 3D vertex snap jitter along bolt spine so crossed ribbons kink organically in 3D space
		float along = COLOR.g;
		float end_pin = sin(along * 3.14159265);
		float seed_p = strike_seed * 19.3 + COLOR.a * 31.7;
		float jx = grad_noise(vec2(along * 9.5 - TIME * 14.0, seed_p));
		float jz = grad_noise(vec2(along * 9.5 - TIME * 14.0, seed_p + 11.4));
		float amp_m = mix(6.5, 2.8, step(0.25, COLOR.r)) * end_pin;
		VERTEX.x += jx * amp_m;
		VERTEX.z += jz * amp_m;
	}
}

void fragment() {
	if (strike_intensity <= 0.005) {
		discard;
	}

	if (v_col.r > 0.85) {
		// Cloud-exit plasma corona & ground impact electric flare + radial sparks
		vec2 q = UV * 2.0 - 1.0;
		float r = length(q);
		if (r > 1.0) {
			discard;
		}
		float core_glow = pow(max(0.0, 1.0 - r), 3.4);
		float ang = atan(q.y, q.x);
		float rays = pow(0.5 + 0.5 * sin(ang * 9.0 + strike_seed * 17.0 + TIME * 24.0), 4.0) * (1.0 - r);
		// Flying spark flecks around impact flare (v_col.g > 0.5 = impact flare, < 0.5 = cloud flare)
		float sparks = 0.0;
		if (v_col.g > 0.5) {
			vec2 sp_uv = q * 7.5 - normalize(q + vec2(0.001)) * (TIME * 9.0);
			float sh = hash21(floor(sp_uv) + strike_seed);
			vec2 sf = fract(sp_uv) - 0.5;
			sparks = smoothstep(0.18, 0.02, length(sf)) * step(0.86, sh) * (1.0 - r) * 2.2;
		}
		float leader_gate = (v_col.g > 0.5) ? smoothstep(0.82, 0.98, strike_progress) : 1.0;
		float e_flare = (core_glow * 1.15 + rays * 0.45 + sparks) * strike_intensity * v_col.b * leader_gate;
		vec3 flare_outer = mix(violet_tint, arc_color, 0.62) * (e_flare * 2.8);
		vec3 flare_inner = core_color * pow(max(core_glow, sparks * 0.65), 1.6) * strike_intensity * 9.5;
		ALBEDO = flare_outer + flare_inner;
		ALPHA = clamp(e_flare, 0.0, 1.0);
	} else {
		// 3D crossed-plane jagged electric plasma bolt & forked branches
		float along = v_col.g;
		// Stepped-leader reveal from cloud top (0.0) down to impact/branch tip (1.0)
		float reach = (v_col.r > 0.25) ? clamp((strike_progress - 0.18) / 0.82, 0.0, 1.0) : strike_progress;
		float leader_mask = 1.0 - smoothstep(reach - 0.04, reach + 0.02, along);
		if (leader_mask <= 0.005) {
			discard;
		}

		// Map ribbon width [-1, 1] and pan multi-octave FBM rapidly downward along UV.y
		float u_centered = UV.x * 2.0 - 1.0;
		float freq_y = (v_col.r > 0.25) ? 14.0 : 22.0;
		vec2 noise_uv = vec2(along * freq_y - TIME * 18.5, strike_seed * 13.1 + v_col.a * 27.3);
		float warp_coarse = fbm_lightning(noise_uv) * 0.52;
		float warp_fine = fbm_lightning(noise_uv * 2.7 + vec2(TIME * 26.0, 5.4)) * 0.22;

		// Secondary micro-filament dancing beside main plasma channel
		float filament_off = fbm_lightning(noise_uv * 1.9 + vec2(-TIME * 21.0, 19.2)) * 0.62;

		float d_main = abs(u_centered + warp_coarse + warp_fine);
		float d_sub = abs(u_centered + filament_off);

		// Taper branch thickness cleanly toward jagged tips
		float tip_taper = (v_col.r > 0.25) ? (1.0 - smoothstep(0.45, 1.0, along) * 0.72) : 1.0;
		float width_scale = max(0.22, v_col.b * tip_taper);

		// Inverse-distance plasma core + smoothstep outer corona mask (prevents rectangular quad edge clipping!)
		float edge_guard = smoothstep(1.0, 0.62, abs(u_centered));
		float hot_core = smoothstep(0.105 * width_scale, 0.014 * width_scale, d_main) * edge_guard;
		float corona = clamp((0.105 * width_scale) / max(0.016, d_main), 0.0, 1.0) * edge_guard;
		float sub_arc = smoothstep(0.055 * width_scale, 0.008, d_sub) * edge_guard * 0.65;

		float gate = leader_mask * strike_intensity;
		float total_i = (hot_core * 1.6 + pow(corona, 1.65) * 0.95 + sub_arc) * gate;
		if (total_i <= 0.01) {
			discard;
		}

		// Keep outer electric cyan-violet plasma below AgX white-desaturation while core blazes white-hot!
		vec3 plasma_chroma = mix(violet_tint, arc_color, clamp(corona * 0.85 + 0.18, 0.0, 1.0));
		vec3 corona_hdr = plasma_chroma * (pow(corona, 1.55) * 3.4 + sub_arc * 4.2) * gate;
		vec3 core_hdr = core_color * (hot_core * emission_boost * 0.85) * gate;
		ALBEDO = corona_hdr + core_hdr;
		ALPHA = clamp(total_i, 0.0, 1.0);
	}
}
