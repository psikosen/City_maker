shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_burley, specular_schlick_ggx;

uniform vec3 silicon_color : source_color = vec3(0.05, 0.09, 0.20);
uniform vec3 grid_color : source_color = vec3(0.68, 0.75, 0.82);

global uniform float weather_wetness;
global uniform float weather_snow_depth;
global uniform float weather_slush;

varying vec3 v_local_pos;
varying vec3 v_local_normal;

float hash21(vec2 p) {
	p = fract(p * vec2(127.1, 311.7));
	p += dot(p, p + 41.9);
	return fract(p.x * p.y);
}

void vertex() {
	if (weather_snow_depth > 0.01 && NORMAL.y > 0.35) {
		VERTEX += NORMAL * (smoothstep(0.35, 0.85, NORMAL.y) * weather_snow_depth * 0.055 * (1.0 - weather_slush * 0.45));
	}
	v_local_pos = VERTEX;
	v_local_normal = NORMAL;
}

void fragment() {
	// Derivative-filtered monocrystalline 0.18m photovoltaic cell array
	vec2 p_uv = v_local_pos.xz / 0.18;
	vec2 cell = fract(p_uv);
	vec2 fw = max(fwidth(p_uv), vec2(0.001));
	float detail_fade = 1.0 - smoothstep(0.25, 0.75, max(fw.x, fw.y));

	float edge_dist = min(min(cell.x, 1.0 - cell.x), min(cell.y, 1.0 - cell.y));
	float corner_dist = abs(cell.x - 0.5) + abs(cell.y - 0.5);

	float seam = 1.0 - smoothstep(0.01, max(0.032, max(fw.x, fw.y) * 1.1), edge_dist);
	float diamond = smoothstep(0.84, 0.90, corner_dist);
	float busbar = (1.0 - smoothstep(0.0, max(0.014, fw.x * 0.9), abs(cell.x - 0.5))) * 0.55;
	float silver_mask = clamp(max(seam, max(diamond, busbar)), 0.0, 1.0) * detail_fade;

	float ndotv = clamp(dot(NORMAL, VIEW), 0.0, 1.0);
	float fresnel = pow(1.0 - ndotv, 3.0);
	vec3 cell_col = mix(silicon_color, vec3(0.14, 0.24, 0.44), fresnel * 0.65);
	vec3 col = mix(cell_col, grid_color, silver_mask * 0.82) * mix(1.0, 0.88, weather_wetness);

	// Rooftop snow blanket on tilted PV glass with warm dark-silicon melt slide near lower edge
	float snow_cov = 0.0;
	if (weather_snow_depth > 0.02 && v_local_normal.y > 0.30) {
		float slide_band = smoothstep(0.15, 0.62, fract(v_local_pos.z * 0.45 + 0.25 * hash21(floor(v_local_pos.xz * 1.2))));
		snow_cov = clamp(smoothstep(0.06, 0.58, weather_snow_depth * (0.55 + 0.65 * slide_band) * (1.0 - weather_slush * 0.45)), 0.0, 0.93);
		vec3 s_col = mix(vec3(0.88, 0.92, 0.98), vec3(0.58, 0.63, 0.69), weather_slush * 0.60);
		col = mix(col, s_col, snow_cov);
	}

	ALBEDO = col;
	ROUGHNESS = mix(mix(mix(0.12, 0.36, silver_mask), 0.05, weather_wetness), mix(0.76, 0.24, weather_slush), snow_cov);
	METALLIC = mix(0.76, 0.90, silver_mask) * (1.0 - snow_cov);
	SPECULAR = mix(0.88, 0.44, snow_cov);
}
