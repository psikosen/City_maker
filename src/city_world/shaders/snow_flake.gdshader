shader_type spatial;
render_mode blend_mix, depth_draw_never, cull_disabled, unshaded;

global uniform float weather_snow;
global uniform float night_factor;
global uniform float sun_elevation;
global uniform float weather_lightning;
global uniform vec2 wind_vector;

varying float v_alpha;
varying float v_seed;
varying float v_dof_bokeh;

void vertex() {
	v_alpha = INSTANCE_CUSTOM.w;
	v_seed = INSTANCE_CUSTOM.z;
	v_dof_bokeh = 0.0;
	if (v_alpha < 0.01) {
		VERTEX = vec3(0.0);
	} else {
		vec3 center_w = MODEL_MATRIX[3].xyz;
		vec3 cam_pos = INV_VIEW_MATRIX[3].xyz;
		vec3 cam_right = INV_VIEW_MATRIX[0].xyz;
		vec3 cam_up = INV_VIEW_MATRIX[1].xyz;

		float cam_dist = length(cam_pos - center_w);
		float cam_fade = smoothstep(0.65, 2.1, cam_dist);
		v_alpha *= cam_fade;
		// Near-camera flakes soften into dreamy out-of-focus bokeh; mid-range flakes show crisp 6-arm crystals
		v_dof_bokeh = 1.0 - smoothstep(1.4, 5.2, cam_dist);

		float flake_t = clamp((INSTANCE_CUSTOM.y - 0.65) / 0.85, 0.0, 1.0);
		float dist_inflate = mix(1.0, 1.55, clamp(cam_dist / 26.0, 0.0, 1.0));
		float sz = mix(0.048, 0.112, flake_t) * dist_inflate * (1.0 + v_dof_bokeh * 0.35);

		float ang = TIME * (0.95 + 0.65 * flake_t) + v_seed;
		float ca = cos(ang);
		float sa = sin(ang);
		vec2 rv = vec2(VERTEX.x * ca - VERTEX.y * sa, VERTEX.x * sa + VERTEX.y * ca);

		// Subtle blizzard wind-streak elongation projected onto camera plane
		float blizzard_t = smoothstep(0.68, 1.0, weather_snow);
		vec3 offset_w = cam_right * (rv.x * sz) + cam_up * (rv.y * sz);
		if (blizzard_t > 0.01) {
			vec3 wind_3d = normalize(vec3(wind_vector.x, -0.55, wind_vector.y) + vec3(0.001));
			offset_w += wind_3d * (VERTEX.x * sz * 0.75 * blizzard_t);
		}
		// Particle TRANSFORM has identity 3x3 basis, so world offset maps 1:1 to local VERTEX without mat4 inverse!
		VERTEX = offset_w;
	}
}

void fragment() {
	if (v_alpha < 0.01) {
		discard;
	}
	vec2 c = UV * 2.0 - 1.0;
	float r = length(c);
	if (r > 1.0) {
		discard;
	}

	// 6-pointed hexagonal dendritic ice crystal + feathery side-branches
	float ang = atan(c.y, c.x);
	float arms6 = pow(0.5 + 0.5 * cos(ang * 6.0), 3.0);
	float barbs12 = pow(0.5 + 0.5 * cos(ang * 12.0), 4.0) * smoothstep(0.22, 0.72, r);
	float dendrite_rad = 0.34 + 0.54 * arms6 + 0.12 * barbs12;
	float crystal = smoothstep(dendrite_rad, dendrite_rad * 0.32, r);
	float hex_core = smoothstep(0.42, 0.10, r);
	float crystal_shape = clamp(max(crystal, hex_core * 0.92), 0.0, 1.0);

	// Blend crisp dendritic crystal with soft optical bokeh disc near camera
	float bokeh_disc = pow(max(0.0, 1.0 - r * r), 1.65);
	float mask = mix(crystal_shape, bokeh_disc * 0.78 + crystal_shape * 0.32, v_dof_bokeh);
	if (mask < 0.02) {
		discard;
	}

	// Ice-crystal tumble sparkle + sunset/night/lightning illumination
	float sparkle = 0.88 + 0.26 * sin(TIME * 4.8 + v_seed * 13.0);
	float sunset_band = smoothstep(-0.12, 0.05, sun_elevation) * (1.0 - smoothstep(0.08, 0.34, sun_elevation));
	vec3 day_col = mix(vec3(0.95, 0.97, 1.02), vec3(1.02, 0.88, 0.78), sunset_band * 0.55) * sparkle;
	vec3 night_col = vec3(0.60, 0.69, 0.82) * sparkle;
	vec3 col = mix(day_col, night_col, night_factor);
	col += vec3(0.55, 0.70, 0.98) * weather_lightning;

	ALBEDO = col;
	ALPHA = clamp(mask * v_alpha * 0.88, 0.0, 1.0);
}
