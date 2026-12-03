shader_type spatial;
render_mode cull_disabled, diffuse_burley, specular_schlick_ggx;

global uniform vec2 wind_vector;
global uniform float weather_wetness;
global uniform float weather_snow_depth;
global uniform float weather_slush;

varying vec3 v_col;
varying float v_sway;
varying vec3 v_local_pos;
varying vec3 v_world_pos;
varying vec3 v_world_normal;

float hash21(vec2 p) {
	p = fract(p * vec2(127.1, 311.7));
	p += dot(p, p + 34.5);
	return fract(p.x * p.y);
}

void vertex() {
	vec3 root_wp = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
	float w_mag = clamp(length(wind_vector), 0.25, 3.0);
	vec2 w_dir = length(wind_vector) > 0.001 ? wind_vector / length(wind_vector) : vec2(0.86, 0.51);
	float phase = dot(root_wp.xz, w_dir * 0.14) + VERTEX.x * 2.1 + VERTEX.z * 1.9;
	float snow_damp = 1.0 - weather_snow_depth * 0.55;
	float sway_amp = COLOR.a * clamp(VERTEX.y * 1.35, 0.0, 1.0) * 0.055 * w_mag * snow_damp;
	float wave = sin(TIME * (2.6 + w_mag * 0.8) + phase) + 0.35 * sin(TIME * 5.1 + phase * 1.7);
	VERTEX.x += w_dir.x * wave * sway_amp;
	VERTEX.z += w_dir.y * wave * sway_amp;
	VERTEX.y -= abs(wave) * sway_amp * 0.16;

	// 3D snow-cushion dome puffing over ornamental bushes, hedges & flower beds
	vec3 wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	if (weather_snow_depth > 0.01) {
		float top_dome = smoothstep(-0.15, 0.65, wn.y) * smoothstep(0.08, 0.48, VERTEX.y);
		VERTEX += normalize(vec3(NORMAL.x * 0.35, max(0.35, NORMAL.y), NORMAL.z * 0.35)) * (top_dome * weather_snow_depth * 0.065 * (1.0 - weather_slush * 0.4));
	}

	v_col = COLOR.rgb;
	v_sway = COLOR.a;
	v_local_pos = VERTEX;
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_world_normal = wn;
}

void fragment() {
	NORMAL = FRONT_FACING ? NORMAL : -NORMAL;
	vec3 col = v_col * mix(1.0, 0.85, weather_wetness);

	float snow_cap = 0.0;
	if (weather_snow_depth > 0.01) {
		float up_face = smoothstep(-0.10, 0.62, v_world_normal.y);
		float height_crown = smoothstep(0.04, 0.38, v_local_pos.y);
		float patch = hash21(floor(v_world_pos.xz * 7.5));
		float raw_s = weather_snow_depth * 1.58 * mix(0.45, 1.0, up_face) * mix(0.55, 1.0, height_crown) - (1.0 - patch) * 0.16;
		snow_cap = clamp(smoothstep(0.04, 0.38, raw_s) * (1.0 - weather_slush * 0.32), 0.0, 0.95);
		vec3 s_col = mix(vec3(0.87, 0.92, 0.98), vec3(0.97, 0.985, 1.00), patch);
		s_col = mix(s_col, vec3(0.58, 0.63, 0.69), weather_slush * 0.55);
		col = mix(col, s_col, snow_cap);
	}

	ALBEDO = col;
	ROUGHNESS = mix(mix(0.66, 0.24, weather_wetness), mix(0.78, 0.26, weather_slush), snow_cap);
	METALLIC = 0.0;
	SPECULAR = mix(mix(0.45, 0.78, weather_wetness), 0.42, snow_cap);
	BACKLIGHT = mix(v_col * 0.38, vec3(0.52, 0.60, 0.68), snow_cap);
}
