shader_type sky;
render_mode use_half_res_pass;

// Procedural 3D Volumetric Cloud & Physical Atmosphere Sky Shader
// Architecture inspired by Bonkahe's SunshineClouds2:
// - Hardware-filtered seamless 3D Worley-FBM shape & detail erosion volumes + 2D macro weather map
// - Nested remap() cauliflower edge erosion weighted by pow(1.0 - shape, smallScalePower)
// - Quadratic wind-swept shear + anvil cloud-top buoyancy profile
// - Coarse-to-fine adaptive step-size raymarching with 4x4 Bayer + IGN dithering
// - Quadratic-out cone light marching, 2-octave multi-scattering, Beer-Powder & vertical sky/ground AO
// - Physical Rayleigh/Mie horizon aerial perspective & high-altitude cirrus layer

uniform sampler2D cloud_weather_tex : repeat_enable, filter_linear_mipmap;
uniform sampler3D cloud_shape_tex : repeat_enable, filter_linear_mipmap;
uniform sampler3D cloud_detail_tex : repeat_enable, filter_linear_mipmap;
uniform bool cloud_tex_ready = false;
uniform int cloud_quality_steps = 22;
uniform vec3 lightning_cloud_dir = vec3(0.0, 0.55, -0.83);

global uniform float night_factor;
global uniform float sun_elevation;
global uniform float weather_cloud_cover;
global uniform float weather_rain;
global uniform float weather_snow;
global uniform float weather_lightning;
global uniform vec2 wind_vector;
global uniform vec3 sun_direction;

const float PI_VAL = 3.14159265;

const mat4 BAYER_4X4 = mat4(
	vec4(0.0 / 16.0, 12.0 / 16.0, 3.0 / 16.0, 15.0 / 16.0),
	vec4(8.0 / 16.0, 4.0 / 16.0, 11.0 / 16.0, 7.0 / 16.0),
	vec4(2.0 / 16.0, 14.0 / 16.0, 1.0 / 16.0, 13.0 / 16.0),
	vec4(10.0 / 16.0, 6.0 / 16.0, 9.0 / 16.0, 5.0 / 16.0)
);

float hash21(vec2 p) {
	p = fract(p * vec2(127.1, 311.7));
	p += dot(p, p + 43.21);
	return fract(p.x * p.y);
}

float hash31(vec3 p) {
	p = fract(p * vec3(127.1, 311.7, 74.7));
	p += dot(p, p + 37.9);
	return fract(p.x * p.y * p.z);
}

float noise2d(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(hash21(i), hash21(i + vec2(1.0, 0.0)), u.x),
		mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x),
		u.y
	);
}

float fbm2(vec2 p) {
	return noise2d(p) * 0.62 + noise2d(p * 2.07 + vec2(17.1, 31.7)) * 0.38;
}

float remap_val(float val, float o_min, float o_max, float n_min, float n_max) {
	return n_min + (val - o_min) * (n_max - n_min) / max(0.0001, o_max - o_min);
}

float quadratic_out(float t) {
	return -t * (t - 2.0);
}

float quadratic_in(float t) {
	return t * t;
}

float get_cloud_dither(vec2 frag_xy) {
	int bx = int(mod(frag_xy.x, 4.0));
	int by = int(mod(frag_xy.y, 4.0));
	float bayer = BAYER_4X4[bx][by];
	float ign = fract(52.9829189 * fract(dot(frag_xy, vec2(0.06711056, 0.00583715))));
	return fract(bayer * 0.65 + ign * 0.35);
}

float hg_phase(float cos_theta, float g) {
	float g2 = g * g;
	return (1.0 - g2) / max(0.001, 4.0 * PI_VAL * pow(1.0 + g2 - 2.0 * g * cos_theta, 1.5));
}

// Dual-lobe Henyey-Greenstein phase: forward silver lining + back-scattered alabaster sunlit cloud faces
float dual_hg_phase(float cos_theta) {
	return mix(hg_phase(cos_theta, 0.68), hg_phase(cos_theta, -0.30), 0.30);
}

// Numerically stable ray distance (km) from ground to curved-earth atmospheric shell at altitude h_km
float ray_sphere_shell_km(float dir_y, float h_km) {
	const float R_EARTH_KM = 6371.0;
	float b = R_EARTH_KM * max(dir_y, 0.0);
	float c_term = h_km * (h_km + 2.0 * R_EARTH_KM);
	return c_term / max(0.0001, sqrt(b * b + c_term) + b);
}

// Height-dependent cumulus / cumulonimbus anvil vertical profile
float cloud_height_gradient(float h_frac, float storm_factor) {
	// Crisp condensation base (flat cumulus bottoms) + buoyant rounded/anvil upper crown
	float bottom = smoothstep(0.0, 0.13, h_frac);
	float top_end = mix(0.84, 0.98, storm_factor);
	float top = 1.0 - smoothstep(mix(0.46, 0.72, storm_factor), top_end, h_frac);
	// Subtle upper anvil bulge during heavy clouds/storms
	float anvil = 1.0 + storm_factor * 0.22 * smoothstep(0.50, 0.85, h_frac);
	return clamp(bottom * top * anvil, 0.0, 1.0);
}

// Fast coarse macro-shape check for empty-space skipping (SunshineClouds2 sampleSceneCoarse)
float sample_cloud_coarse(vec3 pos_km, float h_base, float h_top, float coverage, float storm_factor, vec2 wind_dir, float t_sec) {
	float h_frac = clamp((pos_km.y - h_base) / max(0.05, h_top - h_base), 0.0, 1.0);
	float h_grad = cloud_height_gradient(h_frac, storm_factor);
	if (h_grad <= 0.005) {
		return 0.0;
	}

	// Quadratic wind-swept shear (SunshineClouds2 windSweptPower)
	vec3 wp = pos_km;
	wp.xz += wind_dir * (t_sec * 0.036) + wind_dir * (0.42 * quadratic_in(h_frac));

	float weather_m;
	float large_3d;
	if (cloud_tex_ready) {
		weather_m = textureLod(cloud_weather_tex, wp.xz * 0.028 + vec2(0.17, -0.23), 0.0).r;
		float w_m2 = textureLod(cloud_weather_tex, wp.xz * 0.071 - vec2(t_sec * 0.0012, 0.0), 0.0).r;
		weather_m = mix(weather_m, w_m2, 0.42);
		large_3d = textureLod(cloud_shape_tex, wp * vec3(0.135, 0.21, 0.135), 0.0).r;
	} else {
		weather_m = fbm2(wp.xz * 0.22);
		large_3d = fbm2(wp.xz * 0.52 + vec2(wp.y * 0.7, -wp.y * 0.5));
	}

	// Remap macro air-mass coverage cleanly from sculpted fair-weather cumulus towers to overcast storm decks
	float cov_curve = coverage * coverage;
	float local_cov = clamp(mix(smoothstep(0.28, 0.82, weather_m) * 1.22, 0.28 + weather_m * 0.72, cov_curve) * (0.24 + 1.12 * coverage), 0.0, 1.0);
	float base_cloud = clamp(remap_val(large_3d * h_grad, 1.0 - local_cov, 1.0, 0.0, 1.0), 0.0, 1.0);
	return base_cloud * h_grad;
}

// Full 3D Worley-eroded volumetric cloud density (SunshineClouds2 sampleScene remap cascade)
float sample_cloud_full(vec3 pos_km, float h_base, float h_top, float coverage, float storm_factor, vec2 wind_dir, float t_sec, float lod, bool is_light_sample) {
	float h_frac = clamp((pos_km.y - h_base) / max(0.05, h_top - h_base), 0.0, 1.0);
	float h_grad = cloud_height_gradient(h_frac, storm_factor);
	if (h_grad <= 0.004) {
		return 0.0;
	}

	vec3 wp = pos_km;
	wp.xz += wind_dir * (t_sec * 0.036) + wind_dir * (0.42 * quadratic_in(h_frac));

	// Curl-like turbulent swirl along upper cloud billows (skipped on light/far samples for speed & stability)
	if (!is_light_sample && lod > 0.30 && cloud_tex_ready) {
		float curl_w = (0.35 + 0.65 * h_frac) * smoothstep(0.30, 0.85, lod);
		vec3 swirl_uvw = wp * 0.34 + vec3(0.0, t_sec * 0.008, 0.0);
		float cx = textureLod(cloud_detail_tex, swirl_uvw, 0.0).r * 2.0 - 1.0;
		float cz = textureLod(cloud_detail_tex, swirl_uvw.zyx + vec3(0.37, 0.19, 0.61), 0.0).r * 2.0 - 1.0;
		wp += vec3(cx, cx * cz * 0.22, cz) * (0.20 * curl_w);
	}

	float weather_m;
	float large_3d;
	float med_3d;
	float fine_3d;
	if (cloud_tex_ready) {
		weather_m = textureLod(cloud_weather_tex, wp.xz * 0.028 + vec2(0.17, -0.23), 0.0).r;
		float w_m2 = textureLod(cloud_weather_tex, wp.xz * 0.071 - vec2(t_sec * 0.0012, 0.0), 0.0).r;
		weather_m = mix(weather_m, w_m2, 0.42);
		large_3d = textureLod(cloud_shape_tex, wp * vec3(0.135, 0.21, 0.135), 0.0).r;
		med_3d = textureLod(cloud_shape_tex, wp * vec3(0.31, 0.38, 0.31) + vec3(0.41, 0.13, 0.27), 0.0).r;
		fine_3d = (lod > 0.15) ? textureLod(cloud_detail_tex, wp * 0.78 - vec3(wind_dir.x, 0.15, wind_dir.y) * (t_sec * 0.015), 0.0).r : 0.55;
	} else {
		weather_m = fbm2(wp.xz * 0.22);
		large_3d = fbm2(wp.xz * 0.52 + vec2(wp.y * 0.7, -wp.y * 0.5));
		med_3d = noise2d(wp.xz * 1.35 + wp.y * 1.1);
		fine_3d = noise2d(wp.xz * 2.9 - wp.y * 1.7);
	}

	float cov_curve = coverage * coverage;
	float local_cov = clamp(mix(smoothstep(0.28, 0.82, weather_m) * 1.22, 0.28 + weather_m * 0.72, cov_curve) * (0.24 + 1.12 * coverage), 0.0, 1.0);
	float shape = mix(large_3d, med_3d, 0.38);
	float base_cloud = clamp(remap_val(shape * mix(0.80, 1.08, h_grad), 1.0 - local_cov, 1.0, 0.0, 1.0), 0.0, 1.0);
	if (base_cloud <= 0.003) {
		return 0.0;
	}

	// SunshineClouds2 edge-preserving Worley cauliflower erosion:
	// Erode outer boundaries strongly (pow(1 - base_cloud, 1.35)) while keeping cloud cores dense & fluffy!
	float detail_fbm = mix(med_3d, fine_3d, 0.58 * clamp(lod * 1.2, 0.25, 1.0));
	// Transition wispy fibrous edges near base into billowing cauliflower turrets near cloud tops
	float detail_mod = mix(detail_fbm, 1.0 - detail_fbm, clamp(h_frac * 0.75, 0.0, 0.65));
	float erosion_weight = 0.34 * pow(clamp(1.0 - base_cloud * 0.82, 0.0, 1.0), 1.35) * mix(1.0, 0.55, storm_factor);
	float final_d = clamp(remap_val(base_cloud, (1.0 - detail_mod) * erosion_weight, 1.0, 0.0, 1.0), 0.0, 1.0);

	float edge_fade = smoothstep(0.0, 0.11, h_frac) * (1.0 - smoothstep(0.86, 1.0, h_frac));
	return final_d * edge_fade;
}

vec3 compute_sky_base(vec3 dir, vec3 sun_dir, vec3 moon_dir) {
	float y_up = clamp(dir.y, 0.0, 1.0);
	float horizon = pow(1.0 - y_up, 3.4);
	float day_blend = smoothstep(-0.14, 0.24, sun_elevation);
	float sunset_band = smoothstep(-0.16, 0.03, sun_elevation) * (1.0 - smoothstep(0.06, 0.38, sun_elevation));

	vec3 day_zenith = vec3(0.08, 0.31, 0.85);
	vec3 day_horizon = vec3(0.45, 0.72, 0.96);

	float sun_cos = dot(dir, sun_dir);
	float sun_fwd = pow(max(sun_cos, 0.0), 3.0);
	vec3 dusk_zenith = vec3(0.08, 0.13, 0.34);
	vec3 dusk_horizon = mix(vec3(0.36, 0.32, 0.49), vec3(1.18, 0.46, 0.19), 0.45 + 0.55 * sun_fwd);

	vec3 night_zenith = vec3(0.006, 0.011, 0.025);
	vec3 night_horizon = vec3(0.018, 0.029, 0.056);

	vec3 clear_zenith = mix(night_zenith, day_zenith, day_blend);
	vec3 clear_horizon = mix(night_horizon, day_horizon, day_blend);
	clear_zenith = mix(clear_zenith, dusk_zenith, sunset_band * 0.78);
	clear_horizon = mix(clear_horizon, dusk_horizon, sunset_band * 0.92);

	vec3 col = mix(clear_zenith, clear_horizon, horizon);

	// Solar Mie forward scatter aureole
	if (sun_elevation > -0.18) {
		float mie = hg_phase(sun_cos, 0.78) * 0.44;
		vec3 mie_col = mix(vec3(1.25, 0.56, 0.22), vec3(1.06, 0.97, 0.84), smoothstep(-0.05, 0.32, sun_elevation));
		col += mie_col * mie * (1.0 - smoothstep(0.42, 0.96, weather_cloud_cover) * 0.82) * smoothstep(-0.18, 0.08, sun_elevation);
	}

	// Lunar scatter halo
	float moon_cos = dot(dir, moon_dir);
	if (moon_dir.y > -0.12) {
		float moon_halo = pow(max(moon_cos, 0.0), 22.0) * 0.14;
		col += vec3(0.32, 0.45, 0.68) * moon_halo * night_factor * (1.0 - smoothstep(0.45, 0.95, weather_cloud_cover) * 0.75);
	}

	float storm_veil = smoothstep(0.56, 0.96, weather_cloud_cover);
	vec3 storm_day = mix(vec3(0.28, 0.34, 0.42), vec3(0.44, 0.49, 0.56), horizon);
	vec3 storm_night = mix(vec3(0.014, 0.020, 0.034), vec3(0.052, 0.046, 0.042), horizon);
	vec3 storm_sky = mix(storm_night, storm_day, day_blend);
	col = mix(col, storm_sky, storm_veil * 0.88);

	// Warm downtown dome glow near night horizon
	col += vec3(0.065, 0.045, 0.024) * horizon * night_factor * (0.35 + 0.65 * weather_cloud_cover);
	if (weather_lightning > 0.01) {
		float bolt_glow = pow(max(0.0, dot(dir, normalize(lightning_cloud_dir))), 4.0);
		col += vec3(0.68, 0.80, 1.08) * weather_lightning * (0.24 + 0.38 * storm_veil + 0.52 * bolt_glow);
	}

	if (dir.y < 0.0) {
		vec3 ground_b = mix(vec3(0.022, 0.026, 0.036), vec3(0.22, 0.25, 0.28), day_blend * (1.0 - storm_veil * 0.45));
		col = mix(col, ground_b, smoothstep(0.0, -0.35, dir.y));
	}
	return max(col, vec3(0.0));
}

float star_layer(vec3 dir, float scale, float threshold) {
	vec3 cell = floor(dir * scale);
	float h = hash31(cell);
	if (h < threshold) {
		return 0.0;
	}
	vec3 center = normalize(cell + 0.5 + (vec3(hash31(cell + 1.1), hash31(cell + 2.3), hash31(cell + 3.7)) - 0.5) * 0.55);
	float ang = max(0.0, 1.0 - dot(dir, center));
	float size = 0.0000075 * (320.0 / scale);
	float core = pow(clamp(1.0 - ang / size, 0.0, 1.0), 2.6);
	float twinkle = 0.72 + 0.28 * sin(TIME * (1.8 + h * 3.5) + h * 51.0);
	return core * twinkle;
}

void sky() {
	vec3 dir = normalize(EYEDIR);
	vec3 sun_dir = LIGHT0_ENABLED ? normalize(LIGHT0_DIRECTION) : normalize(sun_direction);
	vec3 moon_dir = LIGHT1_ENABLED ? normalize(LIGHT1_DIRECTION) : -sun_dir;

	if (AT_CUBEMAP_PASS) {
		// Fast analytical sky + cloud ambient bounce for IBL cubemap & reflection probes
		vec3 cubemap_sky = compute_sky_base(dir, sun_dir, moon_dir);
		if (dir.y > 0.02 && weather_cloud_cover > 0.08) {
			float day_blend = smoothstep(-0.14, 0.24, sun_elevation);
			float sunset_band = smoothstep(-0.16, 0.03, sun_elevation) * (1.0 - smoothstep(0.06, 0.38, sun_elevation));
			vec3 c_fill = mix(vec3(0.06, 0.08, 0.13), vec3(0.80, 0.83, 0.89), day_blend);
			c_fill = mix(c_fill, vec3(0.92, 0.54, 0.36), sunset_band * 0.58);
			c_fill = mix(c_fill, vec3(0.32, 0.36, 0.42), max(weather_rain, weather_snow) * 0.6);
			cubemap_sky = mix(cubemap_sky, c_fill, weather_cloud_cover * 0.34);
		}
		COLOR = cubemap_sky;
	} else if (AT_HALF_RES_PASS) {
		if (dir.y <= 0.003 || weather_cloud_cover < 0.015) {
			COLOR = vec3(0.0);
			ALPHA = 0.0;
		} else {
			vec3 light_dir = (sun_elevation > -0.04) ? sun_dir : moon_dir;
			float day_blend = smoothstep(-0.14, 0.24, sun_elevation);
			float sunset_band = smoothstep(-0.16, 0.03, sun_elevation) * (1.0 - smoothstep(0.06, 0.38, sun_elevation));
			float precip = max(weather_rain, weather_snow * 0.85);
			float storm_factor = clamp(smoothstep(0.55, 0.96, weather_cloud_cover) * 0.65 + precip * 0.45, 0.0, 1.0);

			float cos_l = dot(dir, light_dir);
			float phase = dual_hg_phase(cos_l) * 3.6;

			// Atmospheric horizon scattering color for physical aerial perspective fade
			vec3 sky_horizon_col = compute_sky_base(normalize(vec3(dir.x, max(0.04, dir.y * 0.35), dir.z)), sun_dir, moon_dir);

			// Direct sunlit crown color (warm golden-salmon at dawn/dusk, crisp alabaster at noon, cool silver by moonlight)
			vec3 direct_sun_col = mix(vec3(0.18, 0.24, 0.38), vec3(1.26, 1.22, 1.15), day_blend);
			direct_sun_col = mix(direct_sun_col, vec3(1.52, 0.68, 0.32), sunset_band * (0.45 + 0.55 * max(dot(dir, sun_dir), 0.0)));
			direct_sun_col *= mix(1.0, 0.56, precip * 0.70);

			// Sky-zenith top ambient vs warm city/ground-bounce underside ambient (SunshineClouds2 aobase)
			vec3 sky_amb_top = mix(vec3(0.030, 0.046, 0.082), vec3(0.42, 0.56, 0.78), day_blend);
			sky_amb_top = mix(sky_amb_top, vec3(0.52, 0.36, 0.46), sunset_band * 0.65);
			sky_amb_top = mix(sky_amb_top, vec3(0.24, 0.28, 0.35), storm_factor * 0.65);

			vec3 ground_bounce = mix(vec3(0.055, 0.038, 0.022), vec3(0.26, 0.27, 0.30), day_blend);
			ground_bounce = mix(ground_bounce, vec3(0.46, 0.25, 0.18), sunset_band * 0.60);
			ground_bounce = mix(ground_bounce, vec3(0.11, 0.14, 0.19), precip * 0.72);

			// Weather-adaptive 3D cloud deck shell (towering cumulonimbus tops during storms!)
			float h_base = mix(1.42, 1.18, storm_factor);
			float h_top = mix(3.15, 4.35, storm_factor);
			float t0 = ray_sphere_shell_km(dir.y, h_base);
			float max_span = mix(13.5, 16.5, storm_factor);
			float t1 = min(ray_sphere_shell_km(dir.y, h_top), t0 + max_span);

			vec2 wind_dir = length(wind_vector) > 0.01 ? wind_vector : vec2(0.8, 0.4);
			float horizon_atten = smoothstep(0.003, 0.052, dir.y) * exp(-max(t0 - 16.0, 0.0) * 0.038);

			vec3 accum_col = vec3(0.0);
			float trans = 1.0;

			if (t0 < 40.0 && horizon_atten > 0.004) {
				int max_steps = clamp(cloud_quality_steps, 10, 32);
				float base_dt = max(0.055, (t1 - t0) / float(max_steps));
				float min_step = base_dt * 0.68;
				float max_step = base_dt * 1.65;

				float dither = get_cloud_dither(FRAGCOORD.xy);
				float t_cur = t0 + dither * base_dt;

				// Adaptive coarse-to-fine raymarch loop (SunshineClouds2 empty-space skipping + fine cloud stepping)
				for (int i = 0; i < 32; i++) {
					if (i >= max_steps || t_cur >= t1 || trans < 0.022) {
						break;
					}
					vec3 p_km = dir * t_cur;
					float lod = 1.0 - clamp((t_cur - t0) / 22.0, 0.0, 0.85);

					// 1. Cheap coarse macro gate skips empty sky rapidly
					float d_coarse = sample_cloud_coarse(p_km, h_base, h_top, weather_cloud_cover, storm_factor, wind_dir, TIME);
					if (d_coarse <= 0.004) {
						t_cur += max_step;
						continue;
					}

					// 2. Inside potential cloud volume: evaluate full 3D Worley cauliflower erosion
					float d = sample_cloud_full(p_km, h_base, h_top, weather_cloud_cover, storm_factor, wind_dir, TIME, lod, false);
					if (d > 0.005) {
						float step_dt = mix(max_step, min_step, clamp(pow(d, 0.35), 0.0, 1.0));
						float h_frac = clamp((p_km.y - h_base) / (h_top - h_base), 0.0, 1.0);

						// 3. Quadratic-out cone light march toward Sun/Moon (short self-shadow step + long tower shadow reach)
						float od = 0.0;
						const float CONE_REACH_KM = 1.15;
						for (int li = 1; li <= 3; li++) {
							float q_t = quadratic_out(float(li) / 3.0);
							float l_dist = mix(0.11, CONE_REACH_KM, q_t);
							vec3 lp = p_km + light_dir * l_dist;
							if (lp.y >= h_base && lp.y <= h_top) {
								od += sample_cloud_full(lp, h_base, h_top, weather_cloud_cover, storm_factor, wind_dir, TIME, lod * 0.5, true) * (0.38 + 0.24 * float(li));
							}
						}

						// 4. 2-Octave Multi-Scattering + Beer-Powder (Wrenninge / Nubis / SunshineClouds2)
						float ext_coeff = mix(2.75, 3.45, precip);
						float beer_primary = exp(-od * ext_coeff);
						float beer_ms = 0.38 * exp(-od * ext_coeff * 0.28);
						float powder = 1.0 - exp(-d * 3.8);
						float powder_blend = mix(1.0, powder * 1.50 + 0.20, clamp(0.65 - 0.35 * cos_l, 0.15, 0.85));
						float direct_scatter = (beer_primary + beer_ms) * powder_blend * (0.44 + 0.56 * min(phase, 2.5));

						// 5. Vertical sky/ground-bounce ambient occlusion (sample upward canopy occlusion)
						float up_occ = sample_cloud_coarse(p_km + vec3(0.0, 0.26, 0.0), h_base, h_top, weather_cloud_cover, storm_factor, wind_dir, TIME);
						float vert_ao = clamp(1.0 - up_occ * 0.62, 0.22, 1.0);
						vec3 amb_col = mix(ground_bounce, sky_amb_top, smoothstep(0.08, 0.78, h_frac)) * vert_ao;

						vec3 step_col = amb_col + direct_sun_col * direct_scatter;

						// Internal volumetric lightning sheet & localized bolt-origin cell flash inside storm clouds
						if (weather_lightning > 0.01) {
							float bolt_align = max(0.0, dot(dir, normalize(lightning_cloud_dir)));
							float local_hotspot = pow(bolt_align, 12.0) * 2.85 + pow(bolt_align, 3.5) * 0.85;
							float cell_flash = smoothstep(0.18, 0.80, d_coarse) * (1.0 - h_frac * 0.45);
							step_col += vec3(0.74, 0.88, 1.38) * weather_lightning * (0.35 + (1.15 + local_hotspot) * cell_flash);
						}

						// Physical Rayleigh/Mie aerial perspective blend toward distant horizon
						float aerial = 1.0 - exp(-max(t_cur - 2.2, 0.0) * mix(0.026, 0.055, precip));
						step_col = mix(step_col, sky_horizon_col, clamp(aerial, 0.0, 0.86));

						float density_sigma = d * mix(2.45, 3.15, weather_cloud_cover) * horizon_atten;
						float step_alpha = 1.0 - exp(-density_sigma * step_dt * 1.35);

						accum_col += trans * step_col * step_alpha;
						trans *= (1.0 - step_alpha);
						t_cur += step_dt;
					} else {
						t_cur += base_dt;
					}
				}
			}

			// High-altitude windswept ice-crystal cirrus wisps at ~7.2km
			if (trans > 0.08 && dir.y > 0.07) {
				float t_cir = ray_sphere_shell_km(dir.y, 7.2);
				vec2 c_uv = dir.xz * t_cir * 0.082 + wind_dir * (TIME * 0.018);
				vec2 shear = mat2(vec2(0.92, 0.38), vec2(-0.34, 0.94)) * c_uv;
				float c_band = cloud_tex_ready
					? textureLod(cloud_weather_tex, shear * 0.16, 0.0).r
					: fbm2(shear * 1.15);
				float c_fibers = fbm2(shear * vec2(2.4, 0.85) + vec2(c_band * 1.8, -3.1));
				float cir_cov = smoothstep(0.46, 0.84, c_band * 0.62 + c_fibers * 0.38);
				float cir_fade = smoothstep(0.07, 0.24, dir.y) * mix(0.52, 0.14, weather_cloud_cover);
				float cir_alpha = cir_cov * cir_fade * (0.30 + 0.70 * clamp(weather_cloud_cover * 2.2, 0.0, 1.0));
				vec3 cir_col = mix(vec3(0.24, 0.30, 0.44), vec3(1.10, 1.07, 1.03), day_blend);
				cir_col = mix(cir_col, vec3(1.32, 0.68, 0.40), sunset_band * 0.75);
				cir_col += direct_sun_col * hg_phase(cos_l, 0.70) * 0.28 * day_blend;
				accum_col += trans * cir_col * cir_alpha;
				trans *= (1.0 - cir_alpha);
			}

			COLOR = accum_col;
			ALPHA = clamp(1.0 - trans, 0.0, 0.99);
		}
	} else {
		// Full-resolution sky dome: Rayleigh/Mie atmosphere + stars + crisp solar/lunar disks + volumetric cloud composite
		vec3 sky_col = compute_sky_base(dir, sun_dir, moon_dir);
		float cloud_occlude = HALF_RES_COLOR.a;

		if (dir.y > 0.0 && night_factor > 0.28) {
			float vis_star = smoothstep(0.28, 0.80, night_factor) * smoothstep(0.0, 0.28, dir.y) * (1.0 - smoothstep(0.15, 0.72, cloud_occlude));
			if (vis_star > 0.005) {
				float s1 = star_layer(dir, 210.0, 0.992);
				float s2 = star_layer(dir, 390.0, 0.9955) * 0.65;
				float tint = hash31(floor(dir * 210.0) + 9.2);
				vec3 star_col = mix(vec3(0.78, 0.88, 1.0), vec3(1.0, 0.92, 0.78), tint);
				float milky = pow(max(0.0, 1.0 - abs(dot(dir, normalize(vec3(0.55, 0.45, -0.70))))), 3.0);
				float mw_noise = fbm2(dir.xz / (dir.y + 0.5) * 2.2);
				sky_col += vec3(0.020, 0.028, 0.048) * milky * mw_noise * vis_star;
				sky_col += star_col * (s1 + s2) * 1.8 * vis_star;
			}
		}

		if (LIGHT0_ENABLED && sun_elevation > -0.06) {
			float d_sun = dot(dir, sun_dir);
			float sun_disk = smoothstep(0.99935, 0.99968, d_sun);
			vec3 disk_col = mix(vec3(4.2, 1.4, 0.45), vec3(5.5, 5.1, 4.4), smoothstep(-0.02, 0.28, sun_elevation));
			sky_col += disk_col * sun_disk * (1.0 - smoothstep(0.30, 0.85, cloud_occlude)) * (1.0 - weather_rain * 0.8);
		}

		if (LIGHT1_ENABLED || night_factor > 0.05) {
			if (moon_dir.y > -0.05) {
				float d_moon = dot(dir, moon_dir);
				float moon_r = 0.99925;
				float moon_mask = smoothstep(moon_r, moon_r + 0.00018, d_moon);
				if (moon_mask > 0.001) {
					vec3 up_ref = abs(moon_dir.y) > 0.92 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
					vec3 m_t = normalize(cross(up_ref, moon_dir));
					vec3 m_b = cross(moon_dir, m_t);
					vec2 m_uv = vec2(dot(dir - moon_dir, m_t), dot(dir - moon_dir, m_b)) * 32.0;
					float maria = fbm2(m_uv * 1.4 + vec2(3.1, 1.7));
					float phase_shade = smoothstep(-0.35, 0.25, m_uv.x * 0.75 + m_uv.y * 0.25);
					vec3 moon_tex = mix(vec3(0.48, 0.52, 0.60), vec3(0.96, 0.98, 1.04), maria) * mix(0.28, 1.15, phase_shade);
					float moon_vis = clamp(night_factor * 1.1 + 0.12, 0.0, 1.0) * (1.0 - smoothstep(0.30, 0.85, cloud_occlude));
					sky_col = mix(sky_col, moon_tex * 1.35, moon_mask * moon_vis);
				}
			}
		}

		// Composite half-resolution premultiplied volumetric cloud deck
		sky_col = sky_col * (1.0 - HALF_RES_COLOR.a) + HALF_RES_COLOR.rgb;
		COLOR = sky_col;
	}
}
