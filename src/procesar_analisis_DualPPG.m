%% PROCESAR_ANALISIS_DUALPPG.M
% Análisis integral del Proyecto Final: Medición Diferencial Dual-PPG + ECG
% Integra datos personales/antropométricos de Bitacora_P2_Sujetos.csv y los
% registros crudos P2_ALU_SUJ0Y.csv del ESP32.
%
% Entradas requeridas en la misma carpeta que este script:
%   - Bitacora_P2_Sujetos.csv (17 columnas exactas del protocolo)
%   - Archivos crudos P2_ALU_SUJ0Y.csv (Tiempo_us, Etapa, ECG, PPG_OREJA_IR, PPG_DEDO_IR)
%
% Salidas generadas automáticamente en ./resultados_analisis/:
%   - Tabla_0_Demografia_Cohorte.csv   (Bitácora + IMC + Delta_L_cm)
%   - Tabla_1_Calidad_SNR.csv          (Tasas reales, DC%, SNR pre/post notch, estado >=12 dB)
%   - Tabla_2_Hemodinamica_Etapas.csv  (Media±SD y mediana de PAT, dPTT, PWV, SBP, DBP, FC)
%   - Tabla_3_Regresion_Individual.csv (8 modelos OLS por sujeto, M=3)
%   - Tabla_4_Regresion_Grupal.csv     (8 modelos OLS cohorte completa, M=3*N)
%   - Fig1_Deteccion_Fiducial.png
%   - Fig2_Desacoplo_PEP_Etapas.png
%   - Fig3_Regresion_Grupal_SBP_DBP.png
%   - Fig4_Residuales_Modelos.png

clear; clc; close all;

%% 1. CONFIGURACIÓN GENERAL Y LECTURA DE LA BITÁCORA
dir_trabajo = fileparts(mfilename('fullpath'));
if isempty(dir_trabajo), dir_trabajo = pwd; end

dir_salida = fullfile(dir_trabajo, 'resultados_analisis');
if ~exist(dir_salida, 'dir'), mkdir(dir_salida); end

ruta_bitacora = fullfile(dir_trabajo, 'Bitacora_P2_Sujetos.csv');
assert(isfile(ruta_bitacora), 'No se encontró Bitacora_P2_Sujetos.csv en: %s', dir_trabajo);

cols_esperadas = {'ID_Sujeto', 'Iniciales', 'Edad', 'Sexo', 'Estatura_cm', 'Peso_kg', ...
                  'Long_Brazo_cm', 'Long_Oreja_cm', 'SBP1', 'DBP1', 'FC1', ...
                  'SBP2', 'DBP2', 'FC2', 'SBP3', 'DBP3', 'FC3'};

opts = detectImportOptions(ruta_bitacora, 'Delimiter', ',');
opts.VariableNamesLine = 1;
opts = setvartype(opts, {'ID_Sujeto', 'Iniciales', 'Sexo'}, 'string');
bitacora = readtable(ruta_bitacora, opts);

% Validar que existan las 17 columnas obligatorias
faltantes = setdiff(cols_esperadas, bitacora.Properties.VariableNames);
assert(isempty(faltantes), 'Faltan columnas en Bitacora_P2_Sujetos.csv: %s', strjoin(faltantes, ', '));

% Limpiar texto y descartar filas vacías
bitacora.ID_Sujeto = erase(strtrim(bitacora.ID_Sujeto), ".csv");
bitacora.Iniciales = upper(strtrim(bitacora.Iniciales));
bitacora.Sexo      = upper(strtrim(bitacora.Sexo));
bitacora = bitacora(~ismissing(bitacora.ID_Sujeto) & strlength(bitacora.ID_Sujeto) > 0, :);

% Convertir columnas numéricas en caso de haberse re-guardado en Excel/Calc como texto
cols_num = setdiff(cols_esperadas, {'ID_Sujeto', 'Iniciales', 'Sexo'});
for c = 1:numel(cols_num)
    vn = cols_num{c};
    if ~isnumeric(bitacora.(vn))
        bitacora.(vn) = str2double(strrep(string(bitacora.(vn)), ',', '.'));
    end
end

% Calcular variables antropométricas derivadas (Delta L y IMC)
bitacora.Delta_L_cm = bitacora.Long_Brazo_cm - bitacora.Long_Oreja_cm;
bitacora.IMC_kg_m2  = bitacora.Peso_kg ./ ((bitacora.Estatura_cm / 100.0) .^ 2);

num_sujetos = height(bitacora);
assert(num_sujetos > 0, 'La bitácora no contiene registros válidos.');

% Verificar balance de sexo (acepta convención M/F o H/M)
if any(bitacora.Sexo == "H")
    n_h = sum(bitacora.Sexo == "H");
    n_m = sum(bitacora.Sexo == "M");
else
    n_h = sum(bitacora.Sexo == "M");
    n_m = sum(bitacora.Sexo == "F");
end

fprintf('=============================================================================\n');
fprintf(' ANÁLISIS CUANTITATIVO DUAL-PPG + ECG | Sujetos en bitácora: %d (%d H / %d M)\n', ...
    num_sujetos, n_h, n_m);
fprintf('=============================================================================\n');
if num_sujetos < 6
    warning('La rúbrica exige N = 6 voluntarios (3 H / 3 M). Actualmente hay %d.', num_sujetos);
end
if n_h ~= 3 || n_m ~= 3
    warning('Balance de sexo actual: %d H / %d M (Objetivo rúbrica: 3 H / 3 M).', n_h, n_m);
end

% Parámetros DSP del protocolo
fs = 1000;                  % Rejilla temporal uniforme (Hz)
ventana_analisis_s = 40;    % Últimos 40 s de cada etapa (ventana del baumanómetro)

% Filtros Butterworth de fase cero
[b_ppg, a_ppg] = butter(4, [0.5 15] / (fs/2), 'bandpass');   % PPG: orden 4 (0.5-15 Hz)
[b_ecg, a_ecg] = butter(4, [0.5 35] / (fs/2), 'bandpass');   % ECG: orden 4 (0.5-35 Hz)
[b_bs,  a_bs]  = butter(2, [58 62]  / (fs/2), 'stop');       % Rechaza-banda 60 Hz

% Contenedores de resultados
res_snr      = table();
res_etapa    = table();
res_reg_ind  = table();
ejemplo_plot = struct();

%% 2. PROCESAMIENTO POR VOLUNTARIO
for i = 1:num_sujetos
    suj    = bitacora(i, :);
    id_suj = suj.ID_Sujeto;
    ruta_crudo = fullfile(dir_trabajo, id_suj + ".csv");

    if ~isfile(ruta_crudo)
        warning('Archivo no encontrado: %s. Se omite este sujeto.', ruta_crudo);
        continue;
    end
    if isnan(suj.Delta_L_cm) || suj.Delta_L_cm <= 0
        warning('Delta_L inválido (%.2f cm) en bitácora para %s. Se omite.', suj.Delta_L_cm, id_suj);
        continue;
    end

    fprintf('\nProcesando [%d/%d]: %s (%s, %d años, %s, ΔL=%.1f cm)...\n', ...
        i, num_sujetos, id_suj, suj.Iniciales, suj.Edad, suj.Sexo, suj.Delta_L_cm);

    % --- 2.1 Lectura cruda, tasas reales, niveles DC e interpolación spline (Anexo B) ---
    raw = readtable(ruta_crudo, 'CommentStyle', '%');
    t_s       = (double(raw.Tiempo_us) - double(raw.Tiempo_us(1))) * 1e-6;
    etapa     = double(raw.Etapa);
    ecg_raw   = double(raw.ECG);
    oreja_zoh = double(raw.PPG_OREJA_IR);
    dedo_zoh  = double(raw.PPG_DEDO_IR);

    % Quitar filas con NaN si existieran y asegurar marcas de tiempo únicas ordenadas
    ok_row = isfinite(t_s) & isfinite(etapa) & isfinite(ecg_raw) & isfinite(oreja_zoh) & isfinite(dedo_zoh);
    t_s = t_s(ok_row); etapa = etapa(ok_row); ecg_raw = ecg_raw(ok_row);
    oreja_zoh = oreja_zoh(ok_row); dedo_zoh = dedo_zoh(ok_row);

    [t_s, idx_unicos] = unique(t_s, 'sorted');
    etapa     = etapa(idx_unicos);
    ecg_raw   = ecg_raw(idx_unicos);
    oreja_zoh = oreja_zoh(idx_unicos);
    dedo_zoh  = dedo_zoh(idx_unicos);

    dur_s       = t_s(end) - t_s(1);
    fs_ecg_real = (numel(t_s) - 1) / dur_s;

    % Detectar exclusivamente instantes de actualización óptica real (eliminando ZOH)
    idx_nueva_oreja = [true; diff(oreja_zoh) ~= 0];
    idx_nueva_dedo  = [true; diff(dedo_zoh)  ~= 0];
    fs_oreja_real   = (sum(idx_nueva_oreja) - 1) / dur_s;
    fs_dedo_real    = (sum(idx_nueva_dedo)  - 1) / dur_s;

    dc_oreja_pct = 100.0 * median(oreja_zoh) / 262143.0;
    dc_dedo_pct  = 100.0 * median(dedo_zoh)  / 262143.0;

    % Rejilla temporal estrictamente uniforme a 1000 Hz
    t_unif       = (t_s(1) : 1/fs : t_s(end))';
    ecg_1k       = interp1(t_s, ecg_raw, t_unif, 'pchip');
    etapa_1k     = interp1(t_s, etapa,   t_unif, 'nearest');
    ppg_oreja_1k = interp1(t_s(idx_nueva_oreja), oreja_zoh(idx_nueva_oreja), t_unif, 'spline');
    ppg_dedo_1k  = interp1(t_s(idx_nueva_dedo),  dedo_zoh(idx_nueva_dedo),  t_unif, 'spline');

    % Detectar si el AD8232 falló (piso/techo del ADC) para rescatar solo Dual-PPG
    usar_solo_ppg = (median(ecg_raw) < 400) || (median(ecg_raw) > 3700) || (std(ecg_raw) < 15);
    modo_ext = ternary(usar_solo_ppg, "SOLO_PPG", "ECG+PPG");

    % --- 2.2 Acondicionamiento de fase cero (filtfilt) ---
    ecg_notch = filtfilt(b_bs,  a_bs,  ecg_1k);      % Rechaza-banda 58-62 Hz
    ecg_filt  = filtfilt(b_ecg, a_ecg, ecg_notch);   % Pasa-banda 0.5-35 Hz

    % MAX30102 mide luz reflejada: se invierte signo (-1) para que la sístole sea positiva
    % y arg max(dPPG/dt) marque exactamente el pie de ascenso sistólico.
    ppg_oreja_filt = -filtfilt(b_ppg, a_ppg, ppg_oreja_1k);
    ppg_dedo_filt  = -filtfilt(b_ppg, a_ppg, ppg_dedo_1k);

    dppg_oreja = gradient(ppg_oreja_filt, 1/fs);
    dppg_dedo  = gradient(ppg_dedo_filt,  1/fs);

    % --- 2.3 Control de Calidad de Señal (SNR PSD de Welch: Hanning 4 s, 50% traslape) ---
    snr_oreja     = calcular_snr_welch(ppg_oreja_1k, fs, [0.5 12], [15 35]);
    snr_dedo      = calcular_snr_welch(ppg_dedo_1k,  fs, [0.5 12], [15 35]);
    snr_ecg_raw   = calcular_snr_welch(ecg_1k,       fs, [0.5 35], [40 100]);
    snr_ecg_notch = calcular_snr_welch(ecg_notch,    fs, [0.5 35], [40 100]);
    cumple_snr    = (snr_oreja >= 12.0) && (snr_dedo >= 12.0);

    fprintf('  -> fs: ECG=%.1f Hz | Oreja=%.1f Hz (DC=%.1f%%) | Dedo=%.1f Hz (DC=%.1f%%)\n', ...
        fs_ecg_real, fs_oreja_real, dc_oreja_pct, fs_dedo_real, dc_dedo_pct);
    fprintf('  -> SNR: Oreja=%.2f dB | Dedo=%.2f dB [%s] | ECG=%0.2f->%0.2f dB (notch 60 Hz) | Modo=%s\n', ...
        snr_oreja, snr_dedo, ternary(cumple_snr, 'CUMPLE >=12 dB', 'BAJO SNR'), ...
        snr_ecg_raw, snr_ecg_notch, modo_ext);

    fila_snr = table(id_suj, suj.Iniciales, suj.Sexo, dur_s, fs_ecg_real, ...
        fs_oreja_real, fs_dedo_real, dc_oreja_pct, dc_dedo_pct, ...
        snr_oreja, snr_dedo, snr_ecg_raw, snr_ecg_notch, cumple_snr, modo_ext, ...
        'VariableNames', {'ID_Sujeto', 'Iniciales', 'Sexo', 'Duracion_s', 'fs_ECG_Hz', ...
        'fs_Oreja_Hz', 'fs_Dedo_Hz', 'DC_Oreja_pct', 'DC_Dedo_pct', ...
        'SNR_Oreja_dB', 'SNR_Dedo_dB', 'SNR_ECG_SinNotch_dB', 'SNR_ECG_ConNotch_dB', ...
        'Cumple_PPG_12dB', 'Modo_Extraccion'});
    res_snr = [res_snr; fila_snr]; %#ok<AGROW>

    % --- 2.4 Extracción Fiducial por Etapa (Últimos 40 s de Etapas 1, 2 y 3) ---
    delta_L_m     = suj.Delta_L_cm / 100.0;
    nombres_etapa = ["Etapa1_Reposo", "Etapa2_Piernas", "Etapa3_Handgrip"];
    sbp_vec       = [suj.SBP1, suj.SBP2, suj.SBP3];
    dbp_vec       = [suj.DBP1, suj.DBP2, suj.DBP3];
    fc_baum_vec   = [suj.FC1,  suj.FC2,  suj.FC3];

    pat_medias  = nan(3, 1);
    dptt_medias = nan(3, 1);
    tmp_plot    = struct();

    for e = 1:3
        idx_e = find(etapa_1k == e);
        if isempty(idx_e)
            warning('No se encontraron muestras de la Etapa %d en %s.', e, id_suj);
            continue;
        end

        % Ventana coincidente con el baumanómetro (últimos 40 s de la etapa)
        t_fin_e = t_unif(idx_e(end));
        t_ini_w = max(t_unif(idx_e(1)), t_fin_e - ventana_analisis_s);
        mask_w  = (etapa_1k == e) & (t_unif >= t_ini_w) & (t_unif <= t_fin_e);

        tw   = t_unif(mask_w);
        ecgw = ecg_filt(mask_w);
        dpo  = dppg_oreja(mask_w);
        dpd  = dppg_dedo(mask_w);
        ppo  = ppg_oreja_filt(mask_w);
        ppd  = ppg_dedo_filt(mask_w);

        pat_latidos  = [];
        dptt_latidos = [];
        pwv_latidos  = [];
        tR_det = []; tO_det = []; tD_det = [];

        if ~usar_solo_ppg
            % Polaridad automática (solo invierte si el QRS negativo domina claramente)
            if abs(min(ecgw)) > 1.3 * max(ecgw)
                ecgw = -ecgw;
            end
            prom_r = 0.45 * (calc_pct(ecgw, 98) - calc_pct(ecgw, 50));
            [~, locs_R] = findpeaks(ecgw, 'MinPeakDistance', round(0.32 * fs), ...
                'MinPeakProminence', prom_r);

            for k = 1:(numel(locs_R) - 1)
                idx_r = locs_R(k);
                rr_s  = (locs_R(k+1) - idx_r) / fs;
                if rr_s < 0.35 || rr_s > 1.60, continue; end

                % Pie proximal (oreja): arg max(dPPG_prox/dt)
                wo1 = idx_r + round(0.045 * fs);
                wo2 = min(numel(tw), idx_r + round(min(0.280, 0.55 * rr_s) * fs));
                if wo2 <= wo1 + 5, continue; end
                [~, rel_o] = max(dpo(wo1:wo2));
                idx_o = wo1 + rel_o - 1;

                % Pie distal (dedo): arg max(dPPG_dist/dt) posterior a oreja
                wd1 = idx_o + round(0.015 * fs);
                wd2 = min(numel(tw), idx_o + round(min(0.220, 0.45 * rr_s) * fs));
                if wd2 <= wd1 + 5, continue; end
                [~, rel_d] = max(dpd(wd1:wd2));
                idx_d = wd1 + rel_d - 1;

                pat_s  = tw(idx_d) - tw(idx_r);
                dptt_s = tw(idx_d) - tw(idx_o);

                if pat_s >= 0.100 && pat_s <= 0.450 && dptt_s >= 0.015 && dptt_s <= 0.200
                    pat_latidos(end+1, 1)  = pat_s * 1000.0;       % ms
                    dptt_latidos(end+1, 1) = dptt_s * 1000.0;      % ms
                    pwv_latidos(end+1, 1)  = delta_L_m / dptt_s;   % m/s
                    tR_det(end+1, 1) = tw(idx_r); %#ok<AGROW>
                    tO_det(end+1, 1) = tw(idx_o); %#ok<AGROW>
                    tD_det(end+1, 1) = tw(idx_d); %#ok<AGROW>
                end
            end

            valid_b      = filtrar_atipicos(pat_latidos) & filtrar_atipicos(dptt_latidos);
            pat_latidos  = pat_latidos(valid_b);
            dptt_latidos = dptt_latidos(valid_b);
            pwv_latidos  = pwv_latidos(valid_b);
            tR_det = tR_det(valid_b); tO_det = tO_det(valid_b); tD_det = tD_det(valid_b);
            fc_sig_bpm   = 60.0 / median(diff(tw(locs_R)));
        else
            % Modo rescate SOLO DUAL-PPG (sin referencia ECG)
            prom_o = 0.40 * (calc_pct(dpo, 98) - calc_pct(dpo, 50));
            [~, locs_O] = findpeaks(dpo, 'MinPeakDistance', round(0.35 * fs), ...
                'MinPeakProminence', prom_o);

            for k = 1:(numel(locs_O) - 1)
                idx_o = locs_O(k);
                rr_s  = (locs_O(k+1) - idx_o) / fs;
                if rr_s < 0.35 || rr_s > 1.60, continue; end

                wd1 = idx_o + round(0.015 * fs);
                wd2 = min(numel(tw), idx_o + round(min(0.220, 0.45 * rr_s) * fs));
                if wd2 <= wd1 + 5, continue; end
                [~, rel_d] = max(dpd(wd1:wd2));
                idx_d = wd1 + rel_d - 1;

                dptt_s = tw(idx_d) - tw(idx_o);
                if dptt_s >= 0.015 && dptt_s <= 0.200
                    dptt_latidos(end+1, 1) = dptt_s * 1000.0;      % ms
                    pwv_latidos(end+1, 1)  = delta_L_m / dptt_s;   % m/s
                    tO_det(end+1, 1) = tw(idx_o); %#ok<AGROW>
                    tD_det(end+1, 1) = tw(idx_d); %#ok<AGROW>
                end
            end

            valid_b      = filtrar_atipicos(dptt_latidos);
            dptt_latidos = dptt_latidos(valid_b);
            pwv_latidos  = pwv_latidos(valid_b);
            pat_latidos  = nan(size(dptt_latidos));
            tO_det = tO_det(valid_b); tD_det = tD_det(valid_b);
            fc_sig_bpm   = 60.0 / median(diff(tw(locs_O)));
        end

        n_val = numel(dptt_latidos);
        if n_val == 0
            warning('Sin latidos válidos en %s - %s.', id_suj, nombres_etapa(e));
            continue;
        end

        pat_m   = mean(pat_latidos, 'omitnan');
        pat_sd  = std(pat_latidos, 'omitnan');
        pat_med = median(pat_latidos, 'omitnan');
        dptt_m   = mean(dptt_latidos);
        dptt_sd  = std(dptt_latidos);
        dptt_med = median(dptt_latidos);
        pwv_m    = mean(pwv_latidos);
        pwv_sd   = std(pwv_latidos);

        pat_medias(e)  = pat_m;
        dptt_medias(e) = dptt_m;

        fprintf('     E%d (%-15s): n=%2d | FC_sig=%4.1f vs Baum=%3.0f lpm | PAT=%5.1f±%4.1f ms | dPTT=%4.1f±%4.1f ms (med %.1f) | PWV=%.2f±%.2f m/s\n', ...
            e, nombres_etapa(e), n_val, fc_sig_bpm, fc_baum_vec(e), ...
            pat_m, pat_sd, dptt_m, dptt_sd, dptt_med, pwv_m, pwv_sd);

        fila_e = table(id_suj, suj.Iniciales, suj.Edad, suj.Sexo, suj.Delta_L_cm, ...
            modo_ext, e, nombres_etapa(e), n_val, ...
            pat_m, pat_sd, pat_med, dptt_m, dptt_sd, dptt_med, pwv_m, pwv_sd, ...
            sbp_vec(e), dbp_vec(e), fc_baum_vec(e), fc_sig_bpm, ...
            'VariableNames', {'ID_Sujeto', 'Iniciales', 'Edad', 'Sexo', 'Delta_L_cm', ...
            'Modo_Extraccion', 'Etapa', 'Nombre_Etapa', 'N_Latidos', ...
            'PAT_ms_Media', 'PAT_ms_SD', 'PAT_ms_Mediana', ...
            'dPTT_ms_Media', 'dPTT_ms_SD', 'dPTT_ms_Mediana', ...
            'PWV_ms_Media', 'PWV_ms_SD', 'SBP_mmHg', 'DBP_mmHg', 'FC_Baum_lpm', 'FC_Senal_lpm'});
        res_etapa = [res_etapa; fila_e]; %#ok<AGROW>

        % Guardar trazos Etapa 1 y Etapa 2 para Figura 1
        if e == 1 || e == 2
            tmp_plot.(sprintf('e%d', e)) = struct( ...
                't', tw, 'ecg', ecgw, 'ppo', ppo, 'ppd', ppd, ...
                'tR', tR_det, 'tO', tO_det, 'tD', tD_det, 'solo_ppg', usar_solo_ppg);
        end
    end

    % Priorizar para Figura 1 un sujeto con ECG+PPG completo en E1 y E2
    if isfield(tmp_plot, 'e1') && isfield(tmp_plot, 'e2')
        if isempty(fieldnames(ejemplo_plot)) || (ejemplo_plot.solo_ppg && ~usar_solo_ppg)
            ejemplo_plot = tmp_plot;
            ejemplo_plot.id = id_suj;
            ejemplo_plot.solo_ppg = usar_solo_ppg;
        end
    end

    % --- 2.5 Regresión Individual (M = 3 puntos por sujeto) ---
    [reg_ind, ~] = ajustar_ocho_modelos(id_suj, dptt_medias, pat_medias, sbp_vec(:), dbp_vec(:));
    res_reg_ind = [res_reg_ind; reg_ind]; %#ok<AGROW>
end

assert(~isempty(res_etapa), 'No se pudo procesar ningún sujeto. Revisa nombres de archivo y bitácora.');

%% 3. RESUMEN GRUPAL Y DESACOPLO DEL PEP (ETAPA 1 -> ETAPA 2 y ETAPA 1 -> ETAPA 3)
fprintf('\n=============================================================================\n');
fprintf(' RESUMEN HEMODINÁMICO GRUPAL (μ ± σ) Y DESACOPLO DEL PEP\n');
fprintf('=============================================================================\n');

ids_proc = unique(res_etapa.ID_Sujeto, 'stable');
n_proc   = numel(ids_proc);
d_pat_e2 = nan(n_proc, 1);  d_dptt_e2 = nan(n_proc, 1);
d_pat_e3 = nan(n_proc, 1);  d_dptt_e3 = nan(n_proc, 1);

for i = 1:n_proc
    sub = res_etapa(res_etapa.ID_Sujeto == ids_proc(i), :);
    p1 = sub.PAT_ms_Media(sub.Etapa == 1);  p2 = sub.PAT_ms_Media(sub.Etapa == 2);  p3 = sub.PAT_ms_Media(sub.Etapa == 3);
    d1 = sub.dPTT_ms_Media(sub.Etapa == 1); d2 = sub.dPTT_ms_Media(sub.Etapa == 2); d3 = sub.dPTT_ms_Media(sub.Etapa == 3);
    if ~isempty(p1) && ~isempty(p2), d_pat_e2(i)  = 100 * (p2 - p1) / p1; end
    if ~isempty(d1) && ~isempty(d2), d_dptt_e2(i) = 100 * (d2 - d1) / d1; end
    if ~isempty(p1) && ~isempty(p3), d_pat_e3(i)  = 100 * (p3 - p1) / p1; end
    if ~isempty(d1) && ~isempty(d3), d_dptt_e3(i) = 100 * (d3 - d1) / d1; end
end

for e = 1:3
    sub_e = res_etapa(res_etapa.Etapa == e, :);
    if isempty(sub_e), continue; end
    fprintf('Etapa %d (%-15s): PAT=%6.2f±%5.2f ms | dPTT=%5.2f±%4.2f ms | PWV=%5.2f±%4.2f m/s | SBP=%5.1f±%4.1f | DBP=%5.1f±%4.1f mmHg\n', ...
        e, sub_e.Nombre_Etapa(1), ...
        mean(sub_e.PAT_ms_Media, 'omitnan'),  std(sub_e.PAT_ms_Media, 'omitnan'), ...
        mean(sub_e.dPTT_ms_Media, 'omitnan'), std(sub_e.dPTT_ms_Media, 'omitnan'), ...
        mean(sub_e.PWV_ms_Media, 'omitnan'),  std(sub_e.PWV_ms_Media, 'omitnan'), ...
        mean(sub_e.SBP_mmHg, 'omitnan'),      std(sub_e.SBP_mmHg, 'omitnan'), ...
        mean(sub_e.DBP_mmHg, 'omitnan'),      std(sub_e.DBP_mmHg, 'omitnan'));
end

fprintf('\nVariación relativa por precarga (Etapa 1 -> Etapa 2, Elevación de Piernas):\n');
fprintf('  * PAT_dedo  : %+.2f%% ± %.2f%% (Incluye PEP + PTT)\n', mean(d_pat_e2, 'omitnan'), std(d_pat_e2, 'omitnan'));
fprintf('  * dPTT_dual : %+.2f%% ± %.2f%% (PTT vascular puro; cancela PEP)\n', mean(d_dptt_e2, 'omitnan'), std(d_dptt_e2, 'omitnan'));
fprintf('Variación relativa presora (Etapa 1 -> Etapa 3, Handgrip):\n');
fprintf('  * PAT_dedo  : %+.2f%% ± %.2f%%\n', mean(d_pat_e3, 'omitnan'), std(d_pat_e3, 'omitnan'));
fprintf('  * dPTT_dual : %+.2f%% ± %.2f%%\n', mean(d_dptt_e3, 'omitnan'), std(d_dptt_e3, 'omitnan'));

%% 4. MODELADO DE REGRESIÓN GRUPAL (COHORTE COMPLETA: M = 3*N)
[res_reg_grupal, pred_grupales] = ajustar_ocho_modelos( ...
    "COHORTE_GRUPAL", res_etapa.dPTT_ms_Media, res_etapa.PAT_ms_Media, ...
    res_etapa.SBP_mmHg, res_etapa.DBP_mmHg);

fprintf('\n=============================================================================\n');
fprintf(' MODELOS DE REGRESIÓN GRUPAL (M hasta %d pares de datos)\n', height(res_etapa));
fprintf('=============================================================================\n');
disp(res_reg_grupal(:, {'Modelo', 'M_Pares', 'Variable_Obj', 'Predictor', 'Tipo', ...
    'Pendiente_a_c', 'Intercepto_b_d', 'R2', 'RMSE_mmHg'}));

%% 5. EXPORTACIÓN DE TABLAS CSV PARA EL ARTÍCULO IEEE
writetable(bitacora,       fullfile(dir_salida, 'Tabla_0_Demografia_Cohorte.csv'));
writetable(res_snr,        fullfile(dir_salida, 'Tabla_1_Calidad_SNR.csv'));
writetable(res_etapa,      fullfile(dir_salida, 'Tabla_2_Hemodinamica_Etapas.csv'));
writetable(res_reg_ind,    fullfile(dir_salida, 'Tabla_3_Regresion_Individual.csv'));
writetable(res_reg_grupal, fullfile(dir_salida, 'Tabla_4_Regresion_Grupal.csv'));

%% 6. GENERACIÓN Y EXPORTACIÓN DE FIGURAS (300 DPI)
colores_etapa = [0.15 0.45 0.80; 0.15 0.65 0.35; 0.85 0.25 0.20];

% --- FIGURA 1: Señales y Detección Fiducial (Etapa 1 vs Etapa 2) ---
if isfield(ejemplo_plot, 'e1') && isfield(ejemplo_plot, 'e2')
    fig1 = figure('Name', 'Fig 1 - Detección Fiducial Dual-PPG', 'Color', 'w', 'Position', [60 60 1100 640]);
    etapas_f = {'e1', 'e2'};
    titulos_f1 = {'Etapa 1: Línea Base en Reposo', 'Etapa 2: Elevación de Piernas (Precarga)'};
    for col = 1:2
        st = ejemplo_plot.(etapas_f{col});
        t0 = st.t(1) + 5;
        sel = (st.t >= t0) & (st.t <= min(st.t(end), t0 + 3.0));

        subplot(3, 2, col);
        plot(st.t(sel), st.ecg(sel), 'k', 'LineWidth', 1.1); hold on;
        if ~st.solo_ppg && ~isempty(st.tR)
            in_r = (st.tR >= t0) & (st.tR <= t0 + 3.0);
            plot(st.tR(in_r), interp1(st.t, st.ecg, st.tR(in_r)), 'rv', 'MarkerFaceColor', 'r', 'MarkerSize', 6);
        end
        grid on; ylabel('ECG');
        title(sprintf('%s (%s)', titulos_f1{col}, ejemplo_plot.id), 'Interpreter', 'none');
        if col == 1 && ~st.solo_ppg, legend('ECG (Notch+BP)', 'Pico R (t_R)', 'Location', 'northeast'); end

        subplot(3, 2, col + 2);
        plot(st.t(sel), st.ppo(sel), 'b', 'LineWidth', 1.2); hold on;
        in_o = (st.tO >= t0) & (st.tO <= t0 + 3.0);
        plot(st.tO(in_o), interp1(st.t, st.ppo, st.tO(in_o)), 'mo', 'MarkerFaceColor', 'm', 'MarkerSize', 5);
        grid on; ylabel('PPG_{oreja} (AC)');
        if col == 1, legend('PPG Proximal', 'Pie t_{PPG,prox}', 'Location', 'northeast'); end

        subplot(3, 2, col + 4);
        plot(st.t(sel), st.ppd(sel), 'Color', [0 0.55 0.25], 'LineWidth', 1.2); hold on;
        in_d = (st.tD >= t0) & (st.tD <= t0 + 3.0);
        plot(st.tD(in_d), interp1(st.t, st.ppd, st.tD(in_d)), 'ks', 'MarkerFaceColor', 'y', 'MarkerSize', 5);
        grid on; ylabel('PPG_{dedo} (AC)'); xlabel('Tiempo (s)');
        if col == 1, legend('PPG Distal', 'Pie t_{PPG,dist}', 'Location', 'northeast'); end
    end
    guardar_figura(fig1, fullfile(dir_salida, 'Fig1_Deteccion_Fiducial.png'));
end

% --- FIGURA 2: Desacoplo de PEP entre Maniobras ---
fig2 = figure('Name', 'Fig 2 - Desacoplo Hemodinámico por Etapa', 'Color', 'w', 'Position', [100 100 1120 430]);
etiquetas_x = {'1. Reposo', '2. Piernas (Precarga)', '3. Handgrip (Presora)'};
vars_plot   = {'PAT_ms_Media', 'dPTT_ms_Media', 'PWV_ms_Media'};
titulos_f2  = {'PAT_{dedo} (PEP + PTT)', '\DeltaPTT_{dual} (Vascular Puro)', 'PWV_{dual} (Velocidad de Onda)'};
unidades_f2 = {'Tiempo (ms)', 'Tiempo (ms)', 'Velocidad (m/s)'};

for p = 1:3
    subplot(1, 3, p); hold on; grid on;
    medias = nan(1, 3); desvs = nan(1, 3);
    for e = 1:3
        vals = res_etapa.(vars_plot{p})(res_etapa.Etapa == e);
        medias(e) = mean(vals, 'omitnan');
        desvs(e)  = std(vals, 'omitnan');
    end
    bar(1:3, medias, 0.55, 'FaceColor', [0.25 0.50 0.78], 'EdgeColor', 'k');
    errorbar(1:3, medias, desvs, 'k.', 'LineWidth', 1.4, 'CapSize', 8);
    for i = 1:n_proc
        sub_i = res_etapa(res_etapa.ID_Sujeto == ids_proc(i), :);
        [~, ord] = sort(sub_i.Etapa);
        sub_i = sub_i(ord, :);
        plot(sub_i.Etapa, sub_i.(vars_plot{p}), '-o', 'Color', [0.25 0.25 0.25 0.45], 'MarkerSize', 4);
    end
    set(gca, 'XTick', 1:3, 'XTickLabel', etiquetas_x);
    xtickangle(15);
    ylabel(unidades_f2{p});
    title(titulos_f2{p});
end
guardar_figura(fig2, fullfile(dir_salida, 'Fig2_Desacoplo_PEP_Etapas.png'));

% --- FIGURA 3: Dispersión y Ajustes de Regresión Grupal (Lineal y Logarítmico) ---
fig3 = figure('Name', 'Fig 3 - Regresión SBP y DBP (Cohorte)', 'Color', 'w', 'Position', [130 80 1080 740]);
cfg_f3 = {
    'dPTT_ms_Media', 'SBP_mmHg', 1, 2, '\DeltaPTT_{dual} (ms)', 'SBP (mmHg)', 'SBP vs. \DeltaPTT_{dual}';
    'PAT_ms_Media',  'SBP_mmHg', 5, 6, 'PAT_{dedo} (ms)',      'SBP (mmHg)', 'SBP vs. PAT_{dedo}';
    'dPTT_ms_Media', 'DBP_mmHg', 3, 4, '\DeltaPTT_{dual} (ms)', 'DBP (mmHg)', 'DBP vs. \DeltaPTT_{dual}';
    'PAT_ms_Media',  'DBP_mmHg', 7, 8, 'PAT_{dedo} (ms)',      'DBP (mmHg)', 'DBP vs. PAT_{dedo}'
};

for sp = 1:4
    subplot(2, 2, sp); hold on; grid on;
    x_all = res_etapa.(cfg_f3{sp, 1});
    y_all = res_etapa.(cfg_f3{sp, 2});
    idx_lin = cfg_f3{sp, 3};
    idx_log = cfg_f3{sp, 4};

    for e = 1:3
        m = (res_etapa.Etapa == e) & isfinite(x_all) & isfinite(y_all);
        if any(m)
            scatter(x_all(m), y_all(m), 52, colores_etapa(e,:), 'filled', 'MarkerEdgeColor', 'k');
        end
    end

    v_ok = isfinite(x_all) & isfinite(y_all) & (x_all > 0);
    if sum(v_ok) >= 2
        x_grid = linspace(min(x_all(v_ok))*0.95, max(x_all(v_ok))*1.05, 200);
        a_lin = res_reg_grupal.Pendiente_a_c(idx_lin);
        b_lin = res_reg_grupal.Intercepto_b_d(idx_lin);
        a_log = res_reg_grupal.Pendiente_a_c(idx_log);
        b_log = res_reg_grupal.Intercepto_b_d(idx_log);
        if isfinite(a_lin), plot(x_grid, a_lin * x_grid + b_lin, 'k-', 'LineWidth', 1.6); end
        if isfinite(a_log), plot(x_grid, a_log * log(x_grid) + b_log, 'm--', 'LineWidth', 1.6); end
    end

    xlabel(cfg_f3{sp, 5});
    ylabel(cfg_f3{sp, 6});
    title(sprintf('%s | Lin: R^2=%.2f (RMSE=%.1f) | Log: R^2=%.2f (RMSE=%.1f)', ...
        cfg_f3{sp, 7}, ...
        res_reg_grupal.R2(idx_lin), res_reg_grupal.RMSE_mmHg(idx_lin), ...
        res_reg_grupal.R2(idx_log), res_reg_grupal.RMSE_mmHg(idx_log)));
    if sp == 1
        legend('Etapa 1 (Reposo)', 'Etapa 2 (Piernas)', 'Etapa 3 (Handgrip)', ...
            'Ajuste Lineal', 'Ajuste Logarítmico', 'Location', 'best');
    end
end
guardar_figura(fig3, fullfile(dir_salida, 'Fig3_Regresion_Grupal_SBP_DBP.png'));

% --- FIGURA 4: Gráficas de Residuales (Modelos Lineales y Logarítmicos) ---
fig4 = figure('Name', 'Fig 4 - Análisis de Residuales (Lin y Log)', 'Color', 'w', 'Position', [160 100 1080 720]);
pares_res = [1 2; 5 6; 3 4; 7 8];
for sp = 1:4
    m_lin = pares_res(sp, 1);
    m_log = pares_res(sp, 2);
    subplot(2, 2, sp); hold on; grid on;

    pl = pred_grupales{m_lin};
    pg = pred_grupales{m_log};
    if ~isempty(pl.y_hat)
        et_lin = res_etapa.Etapa(pl.idx_valid);
        for e = 1:3
            mk = (et_lin == e);
            if any(mk)
                scatter(pl.y_hat(mk), pl.residuales(mk), 48, colores_etapa(e,:), 'filled', 'MarkerEdgeColor', 'k');
            end
        end
        rmse_l = res_reg_grupal.RMSE_mmHg(m_lin);
        yline( 1.96 * rmse_l, 'r--', 'LineWidth', 1.0);
        yline(-1.96 * rmse_l, 'r--', 'LineWidth', 1.0);
    end
    if ~isempty(pg.y_hat)
        scatter(pg.y_hat, pg.residuales, 38, 'k', '^', 'LineWidth', 1.0);
    end
    yline(0, 'k-', 'LineWidth', 1.2);
    xlabel(sprintf('%s Estimada (mmHg)', res_reg_grupal.Variable_Obj(m_lin)));
    ylabel('Residual y_i - y_{est} (mmHg)');
    title(sprintf('%s vs. %s | RMSE Lin=%.2f | Log=%.2f mmHg', ...
        res_reg_grupal.Variable_Obj(m_lin), res_reg_grupal.Predictor(m_lin), ...
        res_reg_grupal.RMSE_mmHg(m_lin), res_reg_grupal.RMSE_mmHg(m_log)), 'Interpreter', 'none');
    if sp == 1
        legend('E1 (Lin)', 'E2 (Lin)', 'E3 (Lin)', '+1.96·RMSE', '-1.96·RMSE', 'Log', 'Location', 'best');
    end
end
guardar_figura(fig4, fullfile(dir_salida, 'Fig4_Residuales_Modelos.png'));

fprintf('\n=============================================================================\n');
fprintf(' ANÁLISIS FINALIZADO. Tablas y figuras (300 dpi) guardadas en:\n %s\n', dir_salida);
fprintf('=============================================================================\n');

%% ======================== FUNCIONES AUXILIARES ========================

function snr_db = calcular_snr_welch(x, fs, banda_sig, banda_ruido)
    x = detrend(x(:));
    nwin = min(4 * fs, floor(numel(x) / 2));
    nwin = max(nwin, 256);
    win  = hann(nwin);
    [pxx, f] = pwelch(x, win, floor(nwin / 2), [], fs);
    ms = (f >= banda_sig(1))   & (f <= banda_sig(2));
    mn = (f >= banda_ruido(1)) & (f <= banda_ruido(2));
    p_sig   = trapz(f(ms), pxx(ms));
    p_ruido = trapz(f(mn), pxx(mn));
    snr_db  = 10.0 * log10(p_sig / max(p_ruido, eps));
end

function q = calc_pct(x, p)
    x = sort(x(isfinite(x)));
    if isempty(x), q = NaN; return; end
    n = numel(x);
    if n == 1, q = x(1); return; end
    pos = 1 + (p / 100.0) * (n - 1);
    lo  = floor(pos);
    hi  = ceil(pos);
    q   = x(lo) + (pos - lo) * (x(hi) - x(lo));
end

function mask = filtrar_atipicos(v)
    if numel(v) < 4
        mask = true(size(v));
        return;
    end
    med     = median(v);
    mad_val = median(abs(v - med)) * 1.4826;
    if mad_val < eps
        mask = true(size(v));
    else
        mask = abs(v - med) <= 3.0 * mad_val;
    end
end

function [tabla_reg, detalle_pred] = ajustar_ocho_modelos(etiqueta_id, dptt, pat, sbp, dbp)
    % Ajusta los 8 modelos OLS requeridos en la Sección 5.4 del PDF:
    %   1. SBP = a1*dPTT + b1         2. SBP_log = a2*ln(dPTT) + b2
    %   3. DBP = c1*dPTT + d1         4. DBP_log = c2*ln(dPTT) + d2
    %   5. SBP_PAT = a3*PAT + b3      6. SBP_PAT_log = a4*ln(PAT) + b4
    %   7. DBP_PAT = c3*PAT + d3      8. DBP_PAT_log = c4*ln(PAT) + d4
    especs = {
        'SBP_dPTT_Lin',  'SBP', 'dPTT_dual', 'Lineal',      dptt, false, sbp;
        'SBP_dPTT_Log',  'SBP', 'dPTT_dual', 'Logaritmico', dptt, true,  sbp;
        'DBP_dPTT_Lin',  'DBP', 'dPTT_dual', 'Lineal',      dptt, false, dbp;
        'DBP_dPTT_Log',  'DBP', 'dPTT_dual', 'Logaritmico', dptt, true,  dbp;
        'SBP_PAT_Lin',   'SBP', 'PAT_dedo',  'Lineal',      pat,  false, sbp;
        'SBP_PAT_Log',   'SBP', 'PAT_dedo',  'Logaritmico', pat,  true,  sbp;
        'DBP_PAT_Lin',   'DBP', 'PAT_dedo',  'Lineal',      pat,  false, dbp;
        'DBP_PAT_Log',   'DBP', 'PAT_dedo',  'Logaritmico', pat,  true,  dbp
    };

    n_mod = size(especs, 1);
    tabla_reg    = table();
    detalle_pred = cell(n_mod, 1);

    for m = 1:n_mod
        x_orig = especs{m, 5}(:);
        es_log = especs{m, 6};
        y_orig = especs{m, 7}(:);

        valid = isfinite(x_orig) & isfinite(y_orig);
        if es_log, valid = valid & (x_orig > 0); end

        x_v = x_orig(valid);
        y_v = y_orig(valid);
        M   = numel(y_v);

        if M < 2 || std(x_v) < eps
            pendiente = NaN; intercepto = NaN; r2 = NaN; rmse = NaN;
            detalle_pred{m} = struct('y_real', [], 'y_hat', [], 'residuales', [], 'idx_valid', valid);
        else
            x = x_v;
            if es_log, x = log(x_v); end

            X_mat      = [x, ones(M, 1)];
            beta       = X_mat \ y_v;
            pendiente  = beta(1);
            intercepto = beta(2);

            y_hat = X_mat * beta;
            resid = y_v - y_hat;

            ss_res = sum(resid .^ 2);
            ss_tot = sum((y_v - mean(y_v)) .^ 2);
            r2     = 1.0 - (ss_res / max(ss_tot, eps));
            rmse   = sqrt(mean(resid .^ 2));

            detalle_pred{m} = struct('y_real', y_v, 'y_hat', y_hat, 'residuales', resid, 'idx_valid', valid);
        end

        fila = table(string(etiqueta_id), M, string(especs{m, 1}), string(especs{m, 2}), ...
            string(especs{m, 3}), string(especs{m, 4}), pendiente, intercepto, r2, rmse, ...
            'VariableNames', {'ID_Analisis', 'M_Pares', 'Modelo', 'Variable_Obj', ...
            'Predictor', 'Tipo', 'Pendiente_a_c', 'Intercepto_b_d', 'R2', 'RMSE_mmHg'});
        tabla_reg = [tabla_reg; fila]; %#ok<AGROW>
    end
end

function guardar_figura(fig_handle, ruta_png)
    try
        exportgraphics(fig_handle, ruta_png, 'Resolution', 300);
    catch
        saveas(fig_handle, ruta_png);
    end
end

function out = ternary(cond, val_true, val_false)
    if cond, out = val_true; else, out = val_false; end
end