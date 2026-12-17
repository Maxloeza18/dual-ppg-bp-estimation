function registrar_sujeto_dualppg(puerto_com, modo_ejecucion)
% REGISTRAR_SUJETO_DUALPPG Adquisición síncrona Dual-PPG + ECG con monitoreo
% en tiempo real de frecuencia óptica (400 Hz) y recuperación ante fallos.
%
% Uso:
%   registrar_sujeto_dualppg("/dev/ttyUSB0", "piloto")    % Prueba rápida (10 s)
%   registrar_sujeto_dualppg("/dev/ttyUSB0", "completo")  % Protocolo completo (500 s)

    arguments
        puerto_com (1,1) string
        modo_ejecucion (1,1) string {mustBeMember(modo_ejecucion, ["piloto", "completo"])}
    end

    dir_proyecto = fileparts(mfilename('fullpath'));
    if isempty(dir_proyecto)
        dir_proyecto = pwd;
    end

    % 1. CAPTURA DE ANTROPOMETRÍA (UNA SOLA VEZ, SE CONSERVA SI HAY REINTENTO)
    if modo_ejecucion == "piloto"
        id_registro = "PILOTO_" + string(datetime('now', 'Format', 'yyyyMMdd_HHmmss'));
        duracion_objetivo = 10;
    else
        duracion_objetivo = 500;
        ficha = capturar_datos_previos();
        id_registro = ficha.ID_Sujeto;
    end

    ruta_csv_crudo = fullfile(dir_proyecto, id_registro + ".csv");
    if isfile(ruta_csv_crudo)
        resp = input(sprintf('El archivo %s ya existe. ¿Sobrescribir? (S/N): ', id_registro + ".csv"), 's');
        if ~strcmpi(strtrim(resp), 'S')
            fprintf('Operación cancelada para proteger el archivo existente.\n');
            return;
        end
    end

    % Umbrales de vigilancia en tiempo real para los MAX30102 (nominal: 400 Hz)
    FS_PPG_MIN_VALIDA = 300;  % Hz: debajo de esto se considera degradado (ej. 180 Hz)
    FS_PPG_CONGELADO  = 15;   % Hz: debajo de esto se considera congelado/muerto
    INTERVALO_MONITOR = 1.5;  % Segundos entre evaluaciones en segundo plano

    % 2. BUCLE DE ADQUISICIÓN CON REINICIO AUTOMÁTICO ANTE FALLO DE SENSOR
    intento = 0;
    while true
        intento = intento + 1;
        fprintf('\n[Intento #%d] Conectando con ESP32 en %s (460800 baudios)...\n', intento, puerto_com);

        % Al abrir serialport, el pulso DTR/RTS reinicia el ESP32 y destraba los buses I2C
        uart = serialport(puerto_com, 460800, 'Timeout', 8);
        configureTerminator(uart, "LF");
        guardia_puerto = onCleanup(@() liberar_puerto(uart));
        pause(2.5); % Espera a que el ESP32 arranque e inicialice Wire y Wire1

        if modo_ejecucion == "piloto"
            fprintf('Modo PILOTO (10 s): Verifica electrodos ECG, pinza en oreja derecha y dedo índice.\n');
        else
            fprintf('\n--- PREPARACIÓN DEL VOLUNTARIO (%s) ---\n', id_registro);
            fprintf('1. Sentado, espalda apoyada, pies en el suelo y brazo derecho inmóvil al nivel del corazón.\n');
            fprintf('2. Sensores PPG cubiertos con paño opaco; baumanómetro en brazo IZQUIERDO.\n');
            fprintf('3. Ten papel/pluma listos para anotar SBP, DBP y FC en los 3 avisos sonoros.\n');
        end
        input('Presiona ENTER cuando el sujeto esté listo para iniciar: ', 's');

        % Inicio de captura síncrona
        flush(uart, "input");
        writeline(uart, "S");
        crono = tic;

        capacidad_max = (duracion_objetivo + 20) * 50000;
        memoria_bytes = zeros(1, capacidad_max, 'uint8');
        bytes_leidos  = 0;

        % Variables del monitor en segundo plano
        cursor_monitor    = 1;
        t_ultimo_monitor  = 0;
        t_ultimo_paquete  = 0;
        strikes_oreja     = 0;
        strikes_dedo      = 0;
        fallo_sensor      = false;
        motivo_fallo      = "";

        % Banderas de protocolo
        estado_etapa = 0;
        aviso_bp1    = false;
        aviso_bp2    = false;
        aviso_bp3    = false;
        cierre_env   = false;
        ultimo_tick  = -1;

        if modo_ejecucion == "piloto"
            fprintf('Capturando prueba de calibración (10 s) con monitoreo activo...\n');
        else
            fprintf('\n[000 s] ETAPA 0 INICIADA: Reposo basal inicial (60 s). Monitoreo 400 Hz activo.\n');
        end

        while true
            t_actual = toc(crono);

            if t_actual > duracion_objetivo + 15
                fallo_sensor = true;
                motivo_fallo = "Tiempo límite excedido sin recibir cierre del ESP32.";
                break;
            end

            % --- CONTROL DE ETAPAS DEL PROTOCOLO ---
            if modo_ejecucion == "piloto"
                if t_actual >= 10 && ~cierre_env
                    writeline(uart, "X");
                    cierre_env = true;
                end
            else
                if t_actual >= 60 && estado_etapa == 0
                    writeline(uart, "1");
                    estado_etapa = 1;
                    emitir_alerta(1);
                    fprintf('\n>>> [060 s] ETAPA 1 (Reposo, 120 s): Mantener silencio. Baumanómetro a los 140 s.\n');
                end

                if t_actual >= 140 && ~aviso_bp1
                    emitir_alerta(2);
                    fprintf('*** [140 s] MEDICIÓN 1: ¡DISPARA EL BAUMANÓMETRO AHORA! (Anota SBP1, DBP1, FC1) ***\n');
                    aviso_bp1 = true;
                end

                if t_actual >= 180 && estado_etapa == 1
                    writeline(uart, "2");
                    estado_etapa = 2;
                    emitir_alerta(1);
                    fprintf('\n>>> [180 s] ETAPA 2 (Elevación de piernas): ¡SUBIR AMBAS PIERNAS AHORA (45-90°)! (20 s estab + 120 s).\n');
                end

                if t_actual >= 280 && ~aviso_bp2
                    emitir_alerta(2);
                    fprintf('*** [280 s] MEDICIÓN 2: ¡DISPARA EL BAUMANÓMETRO AHORA! (Anota SBP2, DBP2, FC2) ***\n');
                    aviso_bp2 = true;
                end

                if t_actual >= 320 && estado_etapa == 2
                    writeline(uart, "0");
                    estado_etapa = 4;
                    emitir_alerta(1);
                    fprintf('\n>>> [320 s] RECUPERACIÓN POSTURAL (60 s): Bajar piernas al suelo y descansar.\n');
                end

                if t_actual >= 380 && estado_etapa == 4
                    writeline(uart, "3");
                    estado_etapa = 3;
                    emitir_alerta(1);
                    fprintf('\n>>> [380 s] ETAPA 3 (Handgrip): ¡COMENZAR PRENSIÓN MANUAL AHORA! (Borg 5-6/10 por 75 s).\n');
                end

                if t_actual >= 455 && ~aviso_bp3
                    emitir_alerta(2);
                    fprintf('*** [455 s] MEDICIÓN 3: ¡SOLTAR EJERCITADOR Y DISPARAR BAUMANÓMETRO! (Anota SBP3, DBP3, FC3) ***\n');
                    aviso_bp3 = true;
                end

                if t_actual >= 500 && ~cierre_env
                    writeline(uart, "X");
                    cierre_env = true;
                    fprintf('\n>>> [500 s] FINALIZANDO CAPTURA: Esperando cierre del microcontrolador...\n');
                end

                seg_entero = floor(t_actual);
                if mod(seg_entero, 20) == 0 && seg_entero ~= ultimo_tick && seg_entero < 500
                    fprintf('    Tiempo: %3d / 500 s [Sensores OK]\n', seg_entero);
                    ultimo_tick = seg_entero;
                end
            end

            % --- LECTURA NO BLOQUEANTE DEL BUFFER SERIAL ---
            n_disp = uart.NumBytesAvailable;
            if n_disp > 0
                assert(bytes_leidos + n_disp <= capacidad_max, 'Memoria de recepción agotada.');
                paquete = read(uart, n_disp, "uint8");
                memoria_bytes(bytes_leidos + 1 : bytes_leidos + n_disp) = paquete(:).';
                bytes_leidos = bytes_leidos + n_disp;
                t_ultimo_paquete = t_actual;

                ventana_fin = char(memoria_bytes(max(1, bytes_leidos - 200) : bytes_leidos));
                if contains(ventana_fin, '% FIN CAPTURA')
                    break;
                end
                if contains(ventana_fin, 'ERROR_CRITICO')
                    fallo_sensor = true;
                    motivo_fallo = "El ESP32 reportó ERROR_CRITICO en el bus I2C.";
                    break;
                end
            else
                % Verificar si el ESP32 dejó de enviar tramas por completo (> 2.5 s)
                if t_actual > 3.0 && (t_actual - t_ultimo_paquete) > 2.5 && ~cierre_env
                    fallo_sensor = true;
                    motivo_fallo = sprintf('Se perdió la transmisión serial del ESP32 en t = %.1f s.', t_actual);
                    break;
                end
                pause(0.004);
            end

            % --- MONITOR EN SEGUNDO PLANO DE FRECUENCIA DE SENSORES (CADA 1.5 s) ---
            if (t_actual - t_ultimo_monitor) >= INTERVALO_MONITOR && bytes_leidos > cursor_monitor && ~cierre_env
                t_ultimo_monitor = t_actual;
                idx_lf = find(memoria_bytes(cursor_monitor:bytes_leidos) == 10, 1, 'last');

                if ~isempty(idx_lf)
                    fin_trozo = cursor_monitor + idx_lf - 1;
                    txt_trozo = erase(string(char(memoria_bytes(cursor_monitor:fin_trozo))), char(13));
                    cursor_monitor = fin_trozo + 1;

                    lineas_m = splitlines(strip(txt_trozo));
                    ok_m = ~cellfun('isempty', regexp(cellstr(lineas_m), '^\d+,[0-3],\d+,\d+,\d+$', 'once'));
                    lineas_m = lineas_m(ok_m);

                    if numel(lineas_m) >= 30
                        mat_m = sscanf(sprintf('%s\n', lineas_m{:}), '%f,%f,%f,%f,%f', [5 Inf]).';
                        dt_m = (mat_m(end, 1) - mat_m(1, 1)) * 1e-6;

                        if dt_m > 0.2
                            % Tasa real de muestras nuevas (descartando repeticiones ZOH)
                            fs_oreja_live = sum(diff(mat_m(:, 4)) ~= 0) / dt_m;
                            fs_dedo_live  = sum(diff(mat_m(:, 5)) ~= 0) / dt_m;

                            % 1) Revisar congelamiento total (< 15 Hz) -> Aborto inmediato
                            if fs_oreja_live < FS_PPG_CONGELADO || median(mat_m(:, 4)) == 0
                                fallo_sensor = true;
                                motivo_fallo = sprintf('SENSOR OREJA CONGELADO (%.1f Hz) en t = %.1f s. Revisa pinza o cable I2C (GPIO 21/22/27).', fs_oreja_live, t_actual);
                                break;
                            end
                            if fs_dedo_live < FS_PPG_CONGELADO || median(mat_m(:, 5)) == 0
                                fallo_sensor = true;
                                motivo_fallo = sprintf('SENSOR DEDO CONGELADO (%.1f Hz) en t = %.1f s. Revisa sensor o cable I2C (GPIO 18/19/26).', fs_dedo_live, t_actual);
                                break;
                            end

                            % 2) Revisar caída de frecuencia (< 300 Hz, ej. 180 Hz) -> 2 avisos seguidos
                            if fs_oreja_live < FS_PPG_MIN_VALIDA
                                strikes_oreja = strikes_oreja + 1;
                                fprintf('    [AVISO t=%.0fs] Tasa PPG Oreja baja: %.1f Hz (esperado ~400 Hz)\n', t_actual, fs_oreja_live);
                            else
                                strikes_oreja = 0;
                            end

                            if fs_dedo_live < FS_PPG_MIN_VALIDA
                                strikes_dedo = strikes_dedo + 1;
                                fprintf('    [AVISO t=%.0fs] Tasa PPG Dedo baja: %.1f Hz (esperado ~400 Hz)\n', t_actual, fs_dedo_live);
                            else
                                strikes_dedo = 0;
                            end

                            if strikes_oreja >= 2
                                fallo_sensor = true;
                                motivo_fallo = sprintf('CAÍDA DE FRECUENCIA EN OREJA (%.1f Hz vs 400 Hz) en t = %.1f s.', fs_oreja_live, t_actual);
                                break;
                            end
                            if strikes_dedo >= 2
                                fallo_sensor = true;
                                motivo_fallo = sprintf('CAÍDA DE FRECUENCIA EN DEDO (%.1f Hz vs 400 Hz) en t = %.1f s.', fs_dedo_live, t_actual);
                                break;
                            end
                        end
                    end
                end
            end
        end

        % Detener ESP32 y liberar puerto serial inmediatamente
        clear guardia_puerto;

        % --- GESTIÓN DE PAUSA / REINICIO SI SE DETECTÓ UN FALLO ---
        if fallo_sensor
            emitir_alerta(4);
            fprintf('\n====================================================================\n');
            fprintf(' ¡CAPTURA PAUSADA / ABORTADA POR FALLO DE HARDWARE!\n');
            fprintf(' Motivo: %s\n', motivo_fallo);
            fprintf('====================================================================\n');
            fprintf('Acomoda el sensor o cable I2C que falló.\n');

            reintentar = input('¿Deseas volver a empezar desde 0 s con los mismos datos del sujeto? (S/N): ', 's');
            if strcmpi(strtrim(reintentar), 'S')
                fprintf('Reiniciando captura para %s...\n', id_registro);
                continue; % Repite el bucle while conservando 'ficha'
            else
                fprintf('Captura cancelada. No se guardó ningún archivo corrupto.\n');
                return;
            end
        else
            % Captura exitosa sin fallos de sensores -> salir del bucle de reintentos
            break;
        end
    end

    % 3. DECODIFICACIÓN Y GUARDADO DEL ARCHIVO CRUDO DEL ESP32
    crudo_txt = erase(string(char(memoria_bytes(1:bytes_leidos))), char(13));
    renglones = splitlines(strip(crudo_txt));

    cabecera_esperada = "Tiempo_us,Etapa,ECG,PPG_OREJA_IR,PPG_DEDO_IR";
    idx_cab = find(renglones == cabecera_esperada, 1);
    assert(~isempty(idx_cab), 'No se detectó la cabecera CSV del firmware.');

    cuerpo = renglones(idx_cab + 1 : end);
    cuerpo = cuerpo(~startsWith(cuerpo, "%") & strlength(cuerpo) > 0);
    validos = ~cellfun('isempty', regexp(cellstr(cuerpo), '^\d+,[0-3],\d+,\d+,\d+$', 'once'));
    cuerpo = cuerpo(validos);

    num_muestras = numel(cuerpo);
    assert(num_muestras > 500, 'Captura insuficiente: se recibieron menos de 500 muestras.');

    matriz = sscanf(sprintf('%s\n', cuerpo{:}), '%f,%f,%f,%f,%f', [5 Inf]).';
    tabla_cruda = array2table(matriz, 'VariableNames', ...
        {'Tiempo_us', 'Etapa', 'ECG', 'PPG_OREJA_IR', 'PPG_DEDO_IR'});
    writetable(tabla_cruda, ruta_csv_crudo, 'Delimiter', ',');

    % 4. CAPTURA DE DATOS DEL BAUMANÓMETRO Y ACTUALIZACIÓN DE BITÁCORA
    if modo_ejecucion == "completo"
        ficha = capturar_presiones(ficha);
        ruta_bitacora = fullfile(dir_proyecto, "Bitacora_P2_Sujetos.csv");
        guardar_en_bitacora(ruta_bitacora, ficha);
    end

    % 5. DIAGNÓSTICO DE CALIDAD FINAL (FRECUENCIAS REALES, DC Y SNR WELCH)
    evaluar_calidad_senales(matriz, ruta_csv_crudo, id_registro);
end

%% ======================== FUNCIONES AUXILIARES ========================

function ficha = capturar_datos_previos()
    fprintf('\n=== REGISTRO DE ANTROPOMETRÍA DEL VOLUNTARIO ===\n');
    alu = "";
    while isempty(regexp(char(alu), '^[A-Z]{2,5}$', 'once'))
        alu = upper(strtrim(string(input('Tus iniciales como alumno (ej. AARC): ', 's'))));
    end

    num_suj = 0;
    while ~ismember(num_suj, 1:6)
        num_suj = str2double(input('Número de voluntario (1 a 6): ', 's'));
    end
    ficha.ID_Sujeto = sprintf('P2_%s_SUJ%02d', alu, num_suj);

    ini_vol = "";
    while isempty(regexp(char(ini_vol), '^[A-Z]{2,5}$', 'once'))
        ini_vol = upper(strtrim(string(input('Iniciales del voluntario (ej. JPMG): ', 's'))));
    end
    ficha.Iniciales = ini_vol;

    ficha.Edad          = pedir_numero('Edad (años): ', 15, 95);
    sexo = "";
    while ~ismember(sexo, ["M", "F"])
        sexo = upper(strtrim(string(input('Sexo biológico (M = Masculino / F = Femenino): ', 's'))));
    end
    ficha.Sexo          = sexo;
    ficha.Estatura_cm   = pedir_numero('Estatura (cm): ', 120, 220);
    ficha.Peso_kg       = pedir_numero('Peso (kg): ', 35, 180);
    ficha.Long_Brazo_cm = pedir_numero('Distancia horquilla esternal -> punta dedo índice derecho (cm): ', 45, 110);
    ficha.Long_Oreja_cm = pedir_numero('Distancia horquilla esternal -> borde inferior lóbulo oreja derecha (cm): ', 10, 40);
end

function ficha = capturar_presiones(ficha)
    fprintf('\n=== INGRESO DE LECTURAS DEL BAUMANÓMETRO (%s) ===\n', ficha.ID_Sujeto);
    for k = 1:3
        fprintf('--- Etapa %d ---\n', k);
        while true
            sbp = pedir_numero(sprintf('  SBP%d Sistólica (mmHg): ', k), 70, 240);
            dbp = pedir_numero(sprintf('  DBP%d Diastólica (mmHg): ', k), 40, 150);
            if sbp > dbp
                break;
            end
            fprintf('  [Error] La presión sistólica debe ser mayor que la diastólica. Reintenta.\n');
        end
        fc = pedir_numero(sprintf('  FC%d Frecuencia cardíaca (lpm): ', k), 35, 200);
        ficha.(sprintf('SBP%d', k)) = sbp;
        ficha.(sprintf('DBP%d', k)) = dbp;
        ficha.(sprintf('FC%d', k))  = fc;
    end
end

function guardar_en_bitacora(ruta_bitacora, ficha)
    cols = {'ID_Sujeto', 'Iniciales', 'Edad', 'Sexo', 'Estatura_cm', 'Peso_kg', ...
            'Long_Brazo_cm', 'Long_Oreja_cm', 'SBP1', 'DBP1', 'FC1', ...
            'SBP2', 'DBP2', 'FC2', 'SBP3', 'DBP3', 'FC3'};

    nueva_fila = table(string(ficha.ID_Sujeto), string(ficha.Iniciales), ficha.Edad, ...
        string(ficha.Sexo), ficha.Estatura_cm, ficha.Peso_kg, ficha.Long_Brazo_cm, ...
        ficha.Long_Oreja_cm, ficha.SBP1, ficha.DBP1, ficha.FC1, ...
        ficha.SBP2, ficha.DBP2, ficha.FC2, ficha.SBP3, ficha.DBP3, ficha.FC3, ...
        'VariableNames', cols);

    if isfile(ruta_bitacora)
        opts = detectImportOptions(ruta_bitacora);
        opts = setvartype(opts, {'ID_Sujeto', 'Iniciales', 'Sexo'}, 'string');
        bitacora = readtable(ruta_bitacora, opts);
        idx_existente = find(bitacora.ID_Sujeto == nueva_fila.ID_Sujeto, 1);
        if ~isempty(idx_existente)
            bitacora(idx_existente, :) = nueva_fila;
        else
            bitacora = [bitacora; nueva_fila];
        end
    else
        bitacora = nueva_fila;
    end

    writetable(bitacora, ruta_bitacora, 'Delimiter', ',');
    fprintf('Bitácora actualizada correctamente en: %s\n', ruta_bitacora);
end

function evaluar_calidad_senales(matriz, ruta_csv, id_registro)
    t_s = (matriz(:,1) - matriz(1,1)) * 1e-6;
    fs_ecg_real = (size(matriz, 1) - 1) / t_s(end);

    idx_o = [true; diff(matriz(:,4)) ~= 0];
    idx_d = [true; diff(matriz(:,5)) ~= 0];
    fs_oreja_real = (sum(idx_o) - 1) / t_s(end);
    fs_dedo_real  = (sum(idx_d) - 1) / t_s(end);

    dc_oreja = 100 * median(matriz(:,4)) / 262143;
    dc_dedo  = 100 * median(matriz(:,5)) / 262143;

    fs = 1000;
    t_u = (t_s(1) : 1/fs : t_s(end))';
    ecg_u = interp1(t_s, matriz(:,3), t_u, 'pchip');
    ppg_o = interp1(t_s(idx_o), matriz(idx_o, 4), t_u, 'spline');
    ppg_d = interp1(t_s(idx_d), matriz(idx_d, 5), t_u, 'spline');

    snr_oreja = calcular_snr_welch(ppg_o, fs, [0.5 12], [15 35]);
    snr_dedo  = calcular_snr_welch(ppg_d, fs, [0.5 12], [15 35]);
    snr_ecg   = calcular_snr_welch(ecg_u, fs, [0.5 35], [40 100]);

    fprintf('\n==================== REPORTE DE CALIDAD ====================\n');
    fprintf('Archivo guardado : %s\n', ruta_csv);
    fprintf('Frec. ECG        : %.2f Hz (Objetivo: 1000 Hz)\n', fs_ecg_real);
    fprintf('Frec. Oreja PPG  : %.2f Hz (Objetivo: 400 Hz)\n', fs_oreja_real);
    fprintf('Frec. Dedo PPG   : %.2f Hz (Objetivo: 400 Hz)\n', fs_dedo_real);
    fprintf('DC Oreja IR      : %.1f%% (Rango válido: 40%% - 75%%)\n', dc_oreja);
    fprintf('DC Dedo IR       : %.1f%% (Rango válido: 40%% - 75%%)\n', dc_dedo);
    fprintf('SNR Oreja (PPG)  : %.2f dB (Mínimo rúbrica: 12.0 dB)\n', snr_oreja);
    fprintf('SNR Dedo  (PPG)  : %.2f dB (Mínimo rúbrica: 12.0 dB)\n', snr_dedo);
    fprintf('SNR ECG          : %.2f dB\n', snr_ecg);
    fprintf('============================================================\n');

    if snr_oreja < 12 || snr_dedo < 12
        warning('Algún canal PPG tiene SNR < 12 dB. Revisa sujeción, luz parásita o repite la toma.');
    end

    seg_vis = t_u >= max(0, t_u(end) - 5);
    figure('Name', ['Inspección Rápida - ' char(id_registro)]);
    subplot(3,1,1); plot(t_u(seg_vis), ecg_u(seg_vis)); grid on;
    ylabel('ECG (ADC)'); title(['ECG Derivación I (' char(id_registro) ')'], 'Interpreter', 'none');
    subplot(3,1,2); plot(t_u(seg_vis), ppg_o(seg_vis) - mean(ppg_o(seg_vis))); grid on;
    ylabel('Oreja AC'); title(sprintf('PPG Proximal (%.0f Hz | DC=%.1f%% | SNR=%.1f dB)', fs_oreja_real, dc_oreja, snr_oreja));
    subplot(3,1,3); plot(t_u(seg_vis), ppg_d(seg_vis) - mean(ppg_d(seg_vis))); grid on;
    ylabel('Dedo AC'); xlabel('Tiempo (s)');
    title(sprintf('PPG Distal (%.0f Hz | DC=%.1f%% | SNR=%.1f dB)', fs_dedo_real, dc_dedo, snr_dedo));
end

function snr_db = calcular_snr_welch(x, fs, banda_sig, banda_ruido)
    x = detrend(x);
    win = hann(4 * fs);
    [pxx, f] = pwelch(x, win, 2 * fs, [], fs);
    p_sig   = trapz(f(f >= banda_sig(1)   & f <= banda_sig(2)),   pxx(f >= banda_sig(1)   & f <= banda_sig(2)));
    p_ruido = trapz(f(f >= banda_ruido(1) & f <= banda_ruido(2)), pxx(f >= banda_ruido(1) & f <= banda_ruido(2)));
    snr_db  = 10 * log10(p_sig / max(p_ruido, eps));
end

function val = pedir_numero(mensaje, minimo, maximo)
    while true
        val = str2double(input(mensaje, 's'));
        if ~isnan(val) && val >= minimo && val <= maximo
            return;
        end
        fprintf('  Valor inválido. Introduce un número entre %.1f y %.1f.\n', minimo, maximo);
    end
end

function emitir_alerta(repeticiones)
    for i = 1:repeticiones
        beep;
        if i < repeticiones, pause(0.15); end
    end
end

function liberar_puerto(uart)
    try
        writeline(uart, "X");
        clear uart;
    catch
    end
end