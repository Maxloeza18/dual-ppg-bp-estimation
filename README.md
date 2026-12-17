# Estimación Diferencial de Presión Arterial mediante Dual-PPG (Oreja–Dedo) y ECG

Proyecto final de Instrumentación Biomédica. Sistema síncrono ESP32 + AD8232 (ECG Derivación I, 1000 Hz) + doble MAX30102 (PPG IR 880 nm proximal/distal, 400 Hz) para evaluar el desacoplo del periodo de pre-eyección (PEP) y modelar SBP/DBP por regresión lineal y logarítmica (N = 6, M = 18).

## Estructura principal
- `Bitacora_P2_Sujetos.csv`: antropometría y lecturas de esfigmomanómetro (17 columnas, 3 M / 3 F).
- `P2_*_SUJ01.csv` … `P2_*_SUJ06.csv`: registros crudos (500 s por sujeto: Etapa 0–3).
- `registrar_sujeto_dualppg.m`: adquisición serial (460800 baudios) con monitoreo en tiempo real y actualización de bitácora.
- `procesar_analisis_DualPPG.m`: reconstrucción spline a 1000 Hz, Welch SNR, notch 60 Hz + Butterworth pasa-banda, extracción fiducial, regresiones M=3 y M=18, exportación a `resultados_analisis/`.
- `firmware/dual_ppg_ecg_esp32.ino`: firmware cargado en el ESP32.
- `reporte_DualPPG_IEEE.pdf`: artículo final en formato IEEE (≤ 5 páginas).
- `reporte_latex/`: código fuente `.tex` y figuras de Overleaf.

## Mapeo físico de pines (ESP32 encapsulado)
- **AD8232 (ECG):** `OUTPUT` → GPIO 34 (3.3 V / GND).
- **MAX30102 Oreja (`Wire`, proximal):** `SDA` → GPIO 18, `SCL` → GPIO 19, `INT` → GPIO 26 (`LED = 0x32`).
- **MAX30102 Dedo (`Wire1`, distal):** `SDA` → GPIO 21, `SCL` → GPIO 22, `INT` → GPIO 27 (`LED = 0x2A`).

## Reproducibilidad
1. **Adquisición (MATLAB):** conectar ESP32 con laptop en batería y ejecutar:
   ```matlab
   registrar_sujeto_dualppg("/dev/ttyUSB0", "completo")