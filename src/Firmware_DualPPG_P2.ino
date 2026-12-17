// ESP32 Dev Module clásico de dos núcleos. Arduino-ESP32 2.x / 3.x.
// Versión blindada: watchdog de auto-recuperación Dual-I2C + antirrebote en INT.
// S inicia, 0..3 marcan etapas, X termina. MATLAB usa S también para el piloto.
// El ADC, los dos lectores por interrupción y la salida serie se atienden por separado.
#include <Arduino.h>
#include <Wire.h>
#include <esp_arduino_version.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

constexpr uint8_t ECG_PIN = 34;      // Salida analógica del AD8232.
constexpr uint8_t LED_OREJA = 0x32;  // Brillo sensor oreja (~10.0 mA, rango 0x1F..0x3F).
constexpr uint8_t LED_DEDO  = 0x2A;  // Brillo sensor dedo  (~8.4 mA,  rango 0x1F..0x3F).
static_assert(LED_OREJA >= 0x1F && LED_OREJA <= 0x3F, "Revisa LED_OREJA");
static_assert(LED_DEDO  >= 0x1F && LED_DEDO  <= 0x3F, "Revisa LED_DEDO");

constexpr uint8_t MAX_ADDR = 0x57;
constexpr uint8_t REG_INT_STATUS = 0x00, REG_INT_EN = 0x02, REG_FIFO_WR = 0x04, REG_FIFO_DATA = 0x07;
constexpr uint8_t REG_FIFO_CFG = 0x08, REG_MODE = 0x09, REG_SPO2_CFG = 0x0A, REG_LED_RED = 0x0C, REG_LED_IR = 0x0D;
// MAX30102: ADC_RGE=01 (4096 nA), SR=011 (400 Hz), PW=11 (411 us, 18 bits).
constexpr uint8_t CONFIG_OPTICA = (1u << 5) | (3u << 2) | 3u;
constexpr size_t HIST = 128, COLA = 192;
constexpr uint32_t ESPERA_PPG_US = 15000;
constexpr uint32_t ANTIRREBOTE_INT_US = 800;   // Ignora rebotes <0.8 ms (período real = 2.5 ms).
constexpr uint32_t WATCHDOG_PPG_MS = 50;       // Si no hay INT en 50 ms, auto-recupera el canal.
constexpr char CABECERA[] = "Tiempo_us,Etapa,ECG,PPG_OREJA_IR,PPG_DEDO_IR";

struct PuntoIR { uint32_t us, ir; };
struct Canal {
  TwoWire *bus;
  uint8_t sda, scl, irq, led;
  TaskHandle_t tarea;
  uint32_t flanco, lecturas, fallos, recuperaciones;
  bool tieneFlanco;
  PuntoIR hist[HIST];
  size_t siguiente, cantidad;
};
// Pines físicos del montaje actual:
// canal[0] -> Oreja derecha (proximal): Wire,  SDA 18, SCL 19, INT 26
// canal[1] -> Dedo índice   (distal):   Wire1, SDA 21, SCL 22, INT 27
Canal canal[2] = {
  {&Wire,  18, 19, 26, LED_OREJA, nullptr, 0, 0, 0, 0, false, {}, 0, 0},
  {&Wire1, 21, 22, 27, LED_DEDO,  nullptr, 0, 0, 0, 0, false, {}, 0, 0}
};

struct FilaECG { uint32_t us; uint16_t adc; char etapa; };
FilaECG cola[COLA];
size_t entrada = 0, salida = 0, pendientes = 0;
portMUX_TYPE mux = portMUX_INITIALIZER_UNLOCKED;
TaskHandle_t tareaECG = nullptr;
hw_timer_t *temporizador = nullptr;
bool capturando = false, cerrando = false;
char etapa = '0';
const char *falloInicio = nullptr;
uint32_t inicio = 0, duracion = 0, ticksPerdidos = 0, colaPerdida = 0;
uint32_t filasTX = 0, sinAlineacion = 0;
uint32_t baseLect[2], baseErr[2], baseRecup[2], leidas[2], errores[2], recupCap[2];
uint32_t recupReportadas[2] = {0, 0};

bool escribirReg(TwoWire &b, uint8_t reg, uint8_t valor) {
  b.beginTransmission(MAX_ADDR);
  b.write(reg);
  b.write(valor);
  return b.endTransmission() == 0;
}

bool leerReg(TwoWire &b, uint8_t reg, uint8_t *destino, size_t n) {
  b.beginTransmission(MAX_ADDR);
  b.write(reg);
  if (b.endTransmission(false) != 0) return false;
  // En Core 2.x la sobrecarga de size_t recibe uint16_t; en 3.x compila igualmente sin ambigüedad.
  if (b.requestFrom(static_cast<uint16_t>(MAX_ADDR), n, true) != n) return false;
  for (size_t k = 0; k < n; ++k) destino[k] = static_cast<uint8_t>(b.read());
  return true;
}

bool verificarReg(TwoWire &b, uint8_t reg, uint8_t esperado) {
  uint8_t valor;
  return leerReg(b, reg, &valor, 1) && valor == esperado;
}

// Libera la línea SDA si un micro-corte dejó al esclavo MAX30102 reteniendo el bus I2C.
void liberarBusI2C(uint8_t sda, uint8_t scl) {
  pinMode(sda, INPUT_PULLUP);
  pinMode(scl, OUTPUT);
  for (int k = 0; k < 9; ++k) {
    digitalWrite(scl, LOW);
    delayMicroseconds(5);
    digitalWrite(scl, HIGH);
    delayMicroseconds(5);
    if (digitalRead(sda) == HIGH) break;
  }
  pinMode(sda, OUTPUT);
  digitalWrite(sda, LOW);
  delayMicroseconds(5);
  digitalWrite(scl, HIGH);
  delayMicroseconds(5);
  digitalWrite(sda, HIGH);
  delayMicroseconds(5);
  pinMode(sda, INPUT_PULLUP);
  pinMode(scl, INPUT_PULLUP);
}

bool prepararOptica(unsigned i) {
  Canal &c = canal[i];
  TwoWire &b = *c.bus;
  if (!b.begin(static_cast<int>(c.sda), static_cast<int>(c.scl), uint32_t{400000})) return false;
  b.setTimeOut(10);
  if (!verificarReg(b, 0xFF, 0x15) || !escribirReg(b, REG_MODE, 0x40)) return false;
  const uint32_t antes = millis();
  uint8_t modo;
  do {
    if (!leerReg(b, REG_MODE, &modo, 1) || millis() - antes > 200) return false;
    if (modo & 0x40) vTaskDelay(1);
  } while (modo & 0x40);

  // Configuración en reposo. FIFO sin promediado ni rollover, solo PPG_RDY habilitada.
  uint8_t estado[2];
  return escribirReg(b, REG_MODE, 0x83) && escribirReg(b, REG_FIFO_CFG, 0) &&
         escribirReg(b, REG_FIFO_WR, 0) && escribirReg(b, 0x05, 0) && escribirReg(b, 0x06, 0) &&
         escribirReg(b, REG_SPO2_CFG, CONFIG_OPTICA) && escribirReg(b, REG_LED_RED, c.led) &&
         escribirReg(b, REG_LED_IR, c.led) && escribirReg(b, REG_INT_EN, 0x40) &&
         escribirReg(b, 0x03, 0) && leerReg(b, REG_INT_STATUS, estado, 2) &&
         verificarReg(b, REG_SPO2_CFG, CONFIG_OPTICA) && verificarReg(b, REG_FIFO_CFG, 0) &&
         verificarReg(b, REG_INT_EN, 0x40) && verificarReg(b, REG_LED_IR, c.led);
}

void IRAM_ATTR flancoOptico(void *arg) {
  Canal &c = *static_cast<Canal *>(arg);
  const uint32_t sello = micros();
  portENTER_CRITICAL_ISR(&mux);
  // Filtro antirrebote: a 400 Hz el período real es 2500 us; flancos <800 us son ruido en INT.
  if (c.tieneFlanco && static_cast<uint32_t>(sello - c.flanco) < ANTIRREBOTE_INT_US) {
    portEXIT_CRITICAL_ISR(&mux);
    return;
  }
  c.flanco = sello;
  c.tieneFlanco = true;
  portEXIT_CRITICAL_ISR(&mux);
  BaseType_t despertar = pdFALSE;
  vTaskNotifyGiveFromISR(c.tarea, &despertar);
  if (despertar) portYIELD_FROM_ISR();
}

void IRAM_ATTR tickECG() {
  BaseType_t despertar = pdFALSE;
  vTaskNotifyGiveFromISR(tareaECG, &despertar);
  if (despertar) portYIELD_FROM_ISR();
}

// Una lectura corresponde a un flanco solo cuando hay exactamente un par rojo/IR.
// Si hay una ráfaga o un desborde, se drena y se declara la incidencia sin inventar tiempos.
bool leerFifoPorFlanco(Canal &c, uint32_t avisos, uint32_t &ir) {
  TwoWire &b = *c.bus;
  uint8_t punteros[3];
  uint8_t estado[2];
  if (!leerReg(b, REG_FIFO_WR, punteros, 3)) {
    leerReg(b, REG_INT_STATUS, estado, 2);
    return false;
  }
  const uint8_t desborde = punteros[1] & 31;
  int n = (punteros[0] - punteros[2] + 32) % 32;
  if (n == 0 && desborde) n = 32;
  if (n == 0) {
    leerReg(b, REG_INT_STATUS, estado, 2);
    return false;
  }
  const bool aislada = avisos == 1 && n == 1 && !desborde;
  uint8_t datos[24];  // hasta cuatro pares de 6 bytes por transacción
  while (n > 0) {
    const int pares = n > 4 ? 4 : n;
    if (!leerReg(b, REG_FIFO_DATA, datos, 6 * pares)) {
      leerReg(b, REG_INT_STATUS, estado, 2);
      return false;
    }
    n -= pares;
  }
  // Si el pin INT open-drain sigue en LOW tras leer la FIFO, limpiar INT_STATUS para evitar enclavamiento.
  if (digitalRead(c.irq) == LOW) {
    leerReg(b, REG_INT_STATUS, estado, 2);
  }
  if (aislada) {
    ir = (static_cast<uint32_t>(datos[3] & 3) << 16) |
         (static_cast<uint32_t>(datos[4]) << 8) | datos[5];
  }
  return aislada;
}

// Recuperación en caliente de un canal MAX30102 que dejó de disparar INT por >= 50 ms.
void recuperarCanalOptico(unsigned idx) {
  Canal &c = canal[idx];
  TwoWire &b = *c.bus;

  portENTER_CRITICAL(&mux);
  ++c.fallos;
  ++c.recuperaciones;
  c.tieneFlanco = false;
  portEXIT_CRITICAL(&mux);

  // Nivel 1: verificar si el MAX30102 sigue configurado y solo quedó el pin INT enclavado en LOW.
  uint8_t modo = 0, intEn = 0, spo2Cfg = 0;
  const bool sigueVivo = leerReg(b, REG_MODE, &modo, 1) &&
                         leerReg(b, REG_INT_EN, &intEn, 1) &&
                         leerReg(b, REG_SPO2_CFG, &spo2Cfg, 1) &&
                         (modo == 0x03) && (intEn == 0x40) && (spo2Cfg == CONFIG_OPTICA);

  if (sigueVivo) {
    uint8_t estado[2];
    uint32_t dummy = 0;
    leerFifoPorFlanco(c, 2, dummy);        // Drena cualquier muestra acumulada en FIFO
    leerReg(b, REG_INT_STATUS, estado, 2); // Libera línea open-drain INT a HIGH
    if (digitalRead(c.irq) == HIGH) {
      return;
    }
  }

  // Nivel 2: micro-corte de 3.3V o bus I2C bloqueado -> reiniciar bus y reconfigurar solo este sensor.
  detachInterrupt(digitalPinToInterrupt(c.irq));
  b.end();
  liberarBusI2C(c.sda, c.scl);

  const bool okInit = prepararOptica(idx);
  ulTaskNotifyTake(pdTRUE, 0); // Descartar notificaciones pendientes previas al reinicio
  portENTER_CRITICAL(&mux);
  c.tieneFlanco = false;
  portEXIT_CRITICAL(&mux);

  attachInterruptArg(digitalPinToInterrupt(c.irq), flancoOptico, &c, FALLING);
  if (okInit) {
    escribirReg(b, REG_MODE, 0x03);
  } else {
    // Si el cable quedó suelto, espera breve antes del siguiente intento sin bloquear el otro bus ni ECG.
    vTaskDelay(pdMS_TO_TICKS(50));
  }
}

void atenderOptica(void *arg) {
  Canal &c = *static_cast<Canal *>(arg);
  const unsigned idx = (&c == &canal[0]) ? 0u : 1u;
  for (;;) {
    const uint32_t avisos = ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(WATCHDOG_PPG_MS));
    if (avisos == 0) {
      recuperarCanalOptico(idx);
      continue;
    }
    portENTER_CRITICAL(&mux);
    const uint32_t sello = c.flanco;
    portEXIT_CRITICAL(&mux);
    uint32_t ir = 0;
    const bool ok = leerFifoPorFlanco(c, avisos, ir);
    portENTER_CRITICAL(&mux);
    if (ok) {
      if (c.cantidad) {
        const uint32_t intervalo = sello - c.hist[(c.siguiente + HIST - 1) % HIST].us;
        if (intervalo < 1250 || intervalo >= 3750) ++c.fallos;
      }
      c.hist[c.siguiente] = {sello, ir};
      c.siguiente = (c.siguiente + 1) % HIST;
      if (c.cantidad < HIST) ++c.cantidad;
      ++c.lecturas;  // también cuenta dos conversiones consecutivas de igual valor
    } else {
      ++c.fallos;
    }
    portEXIT_CRITICAL(&mux);
  }
}

void adquirirECG(void *) {
  for (;;) {
    const uint32_t avisos = ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
    portENTER_CRITICAL(&mux);
    const bool activa = capturando;
    const uint32_t sesion = inicio;
    const char marca = etapa;
    portEXIT_CRITICAL(&mux);
    if (!activa) continue;
    const uint32_t t = micros(); // instante de la lectura real del ADC
    const uint16_t valor = analogRead(ECG_PIN);
    portENTER_CRITICAL(&mux);
    if (capturando && inicio == sesion) {
      ticksPerdidos += avisos - 1; // se hace solo la conversión real, sin rellenar huecos
      if (pendientes < COLA) {
        cola[entrada] = {t, valor, marca};
        entrada = (entrada + 1) % COLA;
        ++pendientes;
      } else {
        ++colaPerdida;
      }
    }
    portEXIT_CRITICAL(&mux);
  }
}

bool iniciarTimer() {
#if ESP_ARDUINO_VERSION_MAJOR >= 3
  temporizador = timerBegin(1000000);
  if (!temporizador) return false;
  timerAttachInterrupt(temporizador, &tickECG);
  timerAlarm(temporizador, 1000, true, 0);
#else
  temporizador = timerBegin(0, 80, true);
  if (!temporizador) return false;
  timerAttachInterrupt(temporizador, &tickECG, true);
  timerAlarmWrite(temporizador, 1000, true);
  timerAlarmEnable(temporizador);
#endif
  return true;
}

void setup() {
  Serial.setTxBufferSize(4096);
  Serial.begin(460800);
  analogReadResolution(12);
  analogSetPinAttenuation(ECG_PIN, ADC_11db);
  (void)analogRead(ECG_PIN); // inicializa el ADC antes del primer tick de captura
  for (unsigned i = 0; i < 2; ++i) {
    if (!prepararOptica(i)) {
      falloInicio = i == 0 ? "MAX30102 oreja: revisar SDA18/SCL19." : "MAX30102 dedo: revisar SDA21/SCL22.";
      break;
    }
    pinMode(canal[i].irq, INPUT_PULLUP);
    if (xTaskCreatePinnedToCore(atenderOptica, i == 0 ? "IR oreja" : "IR dedo",
                                4096, &canal[i], 4, &canal[i].tarea, 0) != pdPASS) {
      falloInicio = "No se pudo crear la tarea PPG.";
      break;
    }
    attachInterruptArg(digitalPinToInterrupt(canal[i].irq), flancoOptico, &canal[i], FALLING);
    if (!escribirReg(*canal[i].bus, REG_MODE, 0x03) || !verificarReg(*canal[i].bus, REG_MODE, 0x03)) {
      falloInicio = "No se pudo activar el modo SpO2.";
      break;
    }
  }
  if (!falloInicio && (xTaskCreatePinnedToCore(adquirirECG, "ADC ECG", 4096, nullptr, 5,
                                               &tareaECG, 1) != pdPASS || !iniciarTimer())) {
    falloInicio = "No se pudo iniciar el temporizador o la tarea ECG.";
  }
  if (falloInicio) Serial.printf("# ERROR_CRITICO: %s\n", falloInicio);
  else Serial.println("# LISTO: ECG 1000 Hz; IR oreja y dedo 400 Hz (Watchdog activo). S/0/1/2/3/X.");
}

void iniciarCaptura() {
  if (falloInicio) {
    Serial.printf("# ERROR_CRITICO: %s\n", falloInicio);
    return;
  }
  int ausente = -1;
  portENTER_CRITICAL(&mux);
  const uint32_t ahora = micros();
  for (int i = 0; i < 2; ++i) {
    const Canal &c = canal[i];
    if (c.cantidad < 2 || ahora - c.hist[(c.siguiente + HIST - 1) % HIST].us > ESPERA_PPG_US) {
      ausente = i;
      break;
    }
    baseLect[i] = c.lecturas;
    baseErr[i] = c.fallos;
    baseRecup[i] = c.recuperaciones;
    recupReportadas[i] = c.recuperaciones;
  }
  if (ausente < 0) {
    entrada = salida = pendientes = 0;
    ticksPerdidos = colaPerdida = filasTX = sinAlineacion = 0;
    etapa = '0';
    inicio = ahora;
    capturando = true;
  }
  portEXIT_CRITICAL(&mux);
  if (ausente < 0) Serial.println(CABECERA);
  else Serial.printf("# ERROR_CRITICO: Sin muestras IR recientes de %s. Revisa bus, alimentacion e INT.\n",
                     ausente == 0 ? "oreja (GPIO26)" : "dedo (GPIO27)");
}

void detenerCaptura() {
  portENTER_CRITICAL(&mux);
  capturando = false;
  duracion = micros() - inicio;
  for (size_t i = 0; i < 2; ++i) {
    leidas[i] = canal[i].lecturas - baseLect[i];
    errores[i] = canal[i].fallos - baseErr[i];
    recupCap[i] = canal[i].recuperaciones - baseRecup[i];
  }
  portEXIT_CRITICAL(&mux);
  cerrando = true;
}

// Busca por tiempo físico de interrupción (micros con resta modular). El resultado
// se mantiene hasta el siguiente flanco de ese canal. Llamar con mux tomado.
bool irEnInstante(unsigned i, uint32_t t, uint32_t &ir) {
  const Canal &c = canal[i];
  size_t j = c.siguiente;
  for (size_t k = 0; k < c.cantidad; ++k) {
    j = (j + HIST - 1) % HIST;
    if (static_cast<int32_t>(t - c.hist[j].us) >= 0) {
      ir = c.hist[j].ir;
      return true;
    }
  }
  return false;
}

bool transmitirUna() {
  portENTER_CRITICAL(&mux);
  if (!pendientes) {
    portEXIT_CRITICAL(&mux);
    return false;
  }
  const FilaECG fila = cola[salida];
  bool flancosPosteriores = true;
  for (const Canal &c : canal) {
    const uint32_t ultimo = c.hist[(c.siguiente + HIST - 1) % HIST].us;
    if (static_cast<int32_t>(ultimo - fila.us) < 0) flancosPosteriores = false;
  }
  // Esperar el siguiente flanco permite ordenar ECG/IR aunque las tareas I2C terminen en distinto orden.
  if (!flancosPosteriores && micros() - fila.us < ESPERA_PPG_US) {
    portEXIT_CRITICAL(&mux);
    return false;
  }
  uint32_t oreja, dedo;
  const bool hayValores = irEnInstante(0, fila.us, oreja) && irEnInstante(1, fila.us, dedo);
  if (!flancosPosteriores || !hayValores) ++sinAlineacion;
  salida = (salida + 1) % COLA;
  --pendientes;
  portEXIT_CRITICAL(&mux);

  if (hayValores) {
    char linea[64];
    const int n = snprintf(linea, sizeof(linea), "%lu,%c,%u,%lu,%lu\n",
                           (unsigned long)(fila.us - inicio), fila.etapa, (unsigned)fila.adc,
                           (unsigned long)oreja, (unsigned long)dedo);
    if (Serial.write(reinterpret_cast<const uint8_t *>(linea), n) == static_cast<size_t>(n)) ++filasTX;
    else ++sinAlineacion;
  }
  return true;
}

void loop() {
  while (Serial.available() > 0) {
    const char cmd = Serial.read();
    if ((cmd == 'S' || cmd == 's') && !capturando && !cerrando) iniciarCaptura();
    else if (capturando && cmd >= '0' && cmd <= '3') {
      portENTER_CRITICAL(&mux);
      etapa = cmd;
      portEXIT_CRITICAL(&mux);
    } else if (capturando && (cmd == 'X' || cmd == 'x')) detenerCaptura();
  }
  for (unsigned i = 0; i < 48 && transmitirUna(); ++i) {}

  // Notificar recuperaciones en vivo (siempre desde Core 1 entre líneas completas, sin corromper CSV).
  if (capturando) {
    for (unsigned i = 0; i < 2; ++i) {
      portENTER_CRITICAL(&mux);
      const uint32_t actual = canal[i].recuperaciones;
      portEXIT_CRITICAL(&mux);
      if (actual != recupReportadas[i]) {
        recupReportadas[i] = actual;
        Serial.printf("# WARN,RECUP_%s,%lu\n",
                      i == 0 ? "OREJA" : "DEDO",
                      (unsigned long)(actual - baseRecup[i]));
      }
    }
  }

  // Después de X el productor ECG ya no inserta filas. Ambos sensores siguen activos.
  if (cerrando && !pendientes) {
    Serial.printf("# QC,%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu,%lu\n",
                  (unsigned long)duracion, (unsigned long)filasTX, (unsigned long)ticksPerdidos,
                  (unsigned long)colaPerdida, (unsigned long)leidas[0], (unsigned long)leidas[1],
                  (unsigned long)errores[0], (unsigned long)errores[1], (unsigned long)sinAlineacion,
                  (unsigned long)recupCap[0], (unsigned long)recupCap[1]);
    Serial.println("% FIN CAPTURA");
    cerrando = false;
  }
  vTaskDelay(1);
}