# Motor de reglas de scoreo crediticio + staging IFRS 9 (gemelo en R).
#
# Qué es esto, sin adornos: un motor de reglas, no un modelo estimado.
# Nadie corrió una regresión logística sobre una cartera real para sacar
# estos pesos. El logit es un intercepto más ajustes por tramos
# (DTI, días de mora, antigüedad, estabilidad laboral) fijados por
# criterio de riesgo, y la PD sale de ese logit por la sigmoide. Lo que
# sí es real: la aritmética es la misma que corre en el motor Python
# (`credit-risk-scoring-engine`, `src/credit_scoring_engine.py`) y en
# el API Java espejo (`credit-risk-scoring-api-java`,
# `ScoringService.java`), caso por caso, con los mismos números; y el
# intercepto se recalibró el 4 dic 2026 sobre 50,000 préstamos reales
# de LendingClub, de modo que la PD media predicha (19.15%) casi iguala
# la tasa de default observada (19.41%). Este archivo es el gemelo en
# R de esos dos; si los tres discrepan en una solicitud, el bug está
# en uno de los tres y los tests de paridad lo cazan.
#
# La física del asunto, en dos ideas:
#
# 1. Un score es una regla logarítmica, no una nota de examen. La
#    escala 300-850 con base 600 y PDO 40 dice: en 600 puntos las odds
#    de ser bueno son 10:1, y cada 40 puntos las odds se duplican. Es
#    la misma idea que una escala de decibelios o de magnitud sísmica:
#    una diferencia fija de puntos significa un factor fijo de odds,
#    no una suma fija de riesgo. Por eso el score se calcula en
#    log-odds y no en PD directamente: en log-odds el mundo es lineal
#    y se puede sumar evidencia; en PD, no.
#
# 2. La pérdida esperada es un valor esperado en el sentido de la
#    física estadística: EL = PD x LGD x EAD es el promedio sobre
#    muchos créditos idénticos, no una predicción sobre este crédito.
#    Igual que la temperatura es el promedio de la energía cinética de
#    muchas partículas y no dice nada de una sola: un crédito con
#    EL $9,818 no "perderá" $9,818; de cada 100 créditos como él,
#    unos 6 dejarán de pagar y la pérdida media por crédito será
#    esa. Confundir el promedio con el caso individual es el error
#    conceptual más caro de todo el riesgo de crédito.
#
# IFRS 9 en una frase por etapa: Stage 1 es "nada ha cambiado desde
# que se originó el crédito, provisiona 12 meses"; Stage 2 es "el
# riesgo subió de forma significativa (SICR: la PD a 12 meses se
# duplicó contra originación, o 30+ días de mora), provisiona toda la
# vida del crédito"; Stage 3 es "ya es un hecho: 90+ días de mora,
# el crédito está en default y la PD efectiva es 1.0". La PD lifetime
# es supervivencia compuesta: 1 - (1 - PD)^años, la misma fórmula
# que la probabilidad de que un átomo decaiga en N periodos.
#
# Alineado con CNBV CUB e IFRS 9 / NIIF 9 (pérdida crediticia
# esperada). Autor: Wembley Emmanuel Ibarra Tepato.
#
# NOTA DE PARIDAD R vs PYTHON/JAVA (leer antes de tocar el redondeo):
# R redondea mitad al par (round(2.5) == 2, norma IEC 60559) y Java
# usa Math.round (mitad hacia arriba). Para dar el mismo centavo que
# el Python y el Java en la misma solicitud, el redondeo se hace a
# mano con floor(x * 100 + 0.5) / 100, igual que `_round2` en Python.
# Lo mismo vale para el score entero: floor(x + 0.5).

# ---------------------------------------------------------------------------
# Calibración. Todos los números que el scorecard cree, en un solo lugar
# y fuera de la lógica, igual que `scorecard:` en el application.yml del
# API Java. Un oficial de riesgos audita el modelo leyendo esto, no el
# código. Cambia un peso aquí y todo el motor re-precios; cámbialo en
# el código y nadie lo encuentra.
# ---------------------------------------------------------------------------

BASE_SCORE <- 600.0        # Score en las odds ancla (10:1).
PDO <- 40.0                # Puntos que duplican las odds de ser bueno.
TARGET_ODDS <- 10.0        # Odds buenas:malas en el score base. (10:1,
                           # no 50:1: el README original del Python decía
                           # 50:1 y el código traía 10.0. El código manda.)
ANNUAL_RATE <- 0.35        # Tasa nominal anual para construir la cuota.
LOGIT_INTERCEPT <- -1.2069 # El prior, antes de pesar ninguna evidencia.
# Recalibrado el 4 dic 2026 sobre 50,000 préstamos reales de
# LendingClub (era -1.8 con datos sintéticos): corrección de nivel,
# no un modelo nuevo. Los pesos por banda no se tocaron. Con el
# intercepto viejo el motor predecía una PD media de 12.96% contra
# un default observado de 19.41%; con -1.2069 predice 19.15%.
# Cada score baja 34.25 puntos; el mejor alcanzable es 655 y el
# umbral de aprobación automática (680) queda fuera de alcance:
# ningún perfil se auto-aprueba por ahora, y bajar el umbral para
# recuperarlo sería aprobar créditos más riesgosos con el mismo
# sello. Ver docs/recalibration-2026-12-04.md del repo Python.

DTI_HIGH <- 0.50           # DTI > 50%: +1.35 al logit.
DTI_HIGH_WEIGHT <- 1.35
DTI_MID <- 0.40            # DTI 40-50%: +0.70.
DTI_MID_WEIGHT <- 0.70
DTI_LOW <- 0.25            # DTI < 25%: -0.55 (evidencia a favor).
DTI_LOW_WEIGHT <- -0.55

MORA_SEVERE_DAYS <- 90     # 90+ días: default, +2.20 al logit.
MORA_SEVERE_WEIGHT <- 2.20
MORA_MILD_DAYS <- 30       # 30-89 días: +1.10.
MORA_MILD_WEIGHT <- 1.10
MORA_CLEAN_WEIGHT <- -0.60 # Sin mora histórica: -0.60.

HISTORY_LONG_MONTHS <- 36  # 36+ meses de historial: -0.50.
HISTORY_LONG_WEIGHT <- -0.50
HISTORY_SHORT_MONTHS <- 12 # < 12 meses: +0.45.
HISTORY_SHORT_WEIGHT <- 0.45

STABILITY_LONG_MONTHS <- 24 # 24+ meses en el empleo: -0.40.
STABILITY_LONG_WEIGHT <- -0.40
STABILITY_SHORT_MONTHS <- 6  # < 6 meses: +0.50.
STABILITY_SHORT_WEIGHT <- 0.50

LGD_DEFAULT <- 0.45        # Severidad si la solicitud no la declara.
PD_ORIGINACION_DEFAULT <- 0.03 # PD de originación si no se declara.

REJECT_SCORE <- 520        # Debajo de aquí la respuesta siempre es no.
AUTO_SCORE <- 680          # Aprobación automática desde aquí...
AUTO_DTI_MAX <- 0.35       # ...si el DTI no pasa de 35%.
CONDITIONAL_SCORE <- 580   # Aprobación condicionada desde aquí...
CONDITIONAL_DTI_MAX <- 0.45 # ...si el DTI no pasa de 45%.
REJECT_DTI <- 0.60         # Arriba de 60% de DTI no queda holgura para
                           # un choque (una quincena perdida, una
                           # urgencia médica): el modelo deja de prestar.

SICR_RATIO <- 2.0          # La PD a 12m se duplicó contra originación.

# Factor y offset de la regla de conversión log-odds -> puntos:
# score = offset + factor * ln(odds). Con PDO 40, factor =
# 40 / ln(2): cada 40 puntos, ln(odds) crece ln(2), o sea las
# odds se duplican. El offset ancla la regla en 600 puntos
# cuando las odds son 10:1.
SCORE_FACTOR <- PDO / log(2.0)
SCORE_OFFSET <- BASE_SCORE - SCORE_FACTOR * log(TARGET_ODDS)


#' Redondeo a 2 decimales, mitad hacia arriba (Math.round de Java).
#'
#' R redondea mitad al par; el gemelo Java redondea mitad hacia arriba.
#' Para que los tres motores den el mismo centavo en la misma solicitud,
#' el redondeo se hace a mano: floor(x * 100 + 0.5) / 100.
#'
#' Hay una segunda razón para no usar round() de R en dinero: round()
#' de R falla en totales grandes. Verificado en esta máquina:
#' round(69132969.8, 2) == 69132970 y round(65665493.13, 2) == 65665493,
#' mientras sprintf("%.2f") y esta función dan 69132969.80 y 65665493.13,
#' que son los valores que Python (y math.fsum) confirman. En las
#' métricas pequeñas (KS, AUROC, IV, PSI, < 1) round() de R sí es
#' fiable y se usa, igual que round() de Python ahí.
round2_half_up <- function(value) {
  floor(value * 100.0 + 0.5) / 100.0
}


#' Redondeo a entero, mitad hacia arriba (Math.round de Java).
round_int_half_up <- function(value) {
  as.integer(floor(value + 0.5))
}


#' Cuota mensual de una anualidad.
#'
#' Un crédito es una serie geométrica, y la cuota mensual es la cantidad
#' que hace que el valor presente de todas las cuotas iguale el principal
#' a la tasa mensual.
monthly_payment <- function(amount, term_months) {
  monthly_rate <- ANNUAL_RATE / 12.0
  if (monthly_rate > 0 && term_months > 0) {
    return(amount * monthly_rate / (1.0 - (1.0 + monthly_rate) ^ (-term_months)))
  }
  amount / max(term_months, 1)
}


#' Logit del scorecard: intercepto más ajustes por tramos.
#'
#' Cada pieza de evidencia empuja el logit hacia arriba (más riesgo) o
#' hacia abajo (más seguro). Las bandas son funciones escalón a
#' propósito: el underwriting quiere umbrales que un humano pueda
#' explicar en comité.
compute_logit <- function(dti, mora_days, history_months, stability_months) {
  logit <- LOGIT_INTERCEPT
  if (dti > DTI_HIGH) {
    logit <- logit + DTI_HIGH_WEIGHT
  } else if (dti > DTI_MID) {
    logit <- logit + DTI_MID_WEIGHT
  } else if (dti < DTI_LOW) {
    logit <- logit + DTI_LOW_WEIGHT
  }
  if (mora_days >= MORA_SEVERE_DAYS) {
    logit <- logit + MORA_SEVERE_WEIGHT
  } else if (mora_days >= MORA_MILD_DAYS) {
    logit <- logit + MORA_MILD_WEIGHT
  } else if (mora_days == 0) {
    logit <- logit + MORA_CLEAN_WEIGHT
  }
  if (history_months >= HISTORY_LONG_MONTHS) {
    logit <- logit + HISTORY_LONG_WEIGHT
  } else if (history_months < HISTORY_SHORT_MONTHS) {
    logit <- logit + HISTORY_SHORT_WEIGHT
  }
  if (stability_months >= STABILITY_LONG_MONTHS) {
    logit <- logit + STABILITY_LONG_WEIGHT
  } else if (stability_months < STABILITY_SHORT_MONTHS) {
    logit <- logit + STABILITY_SHORT_WEIGHT
  }
  logit
}


#' Score 300-850 desde las odds de ser bueno.
#'
#' La escala es una regla de log-odds: cada PDO puntos (40) duplica las
#' odds de ser bueno. El recorte en 300 y 850 es honestidad, no
#' generosidad: más allá de esas odds el modelo está extrapolando, y un
#' score no debe pretender saber más de lo que los datos dicen.
score_from_odds <- function(odds) {
  raw <- SCORE_OFFSET + SCORE_FACTOR * log(odds)
  min(850L, max(300L, round_int_half_up(raw)))
}


#' Stage IFRS 9 y PD efectiva.
#'
#' Stage 2 es el modelo admitiendo que el mundo cambió. Cuando la PD a
#' 12 meses se duplicó contra originación (SICR) o el acreditado trae
#' 30+ días de mora, el horizonte se estira de 12 meses a toda la vida
#' del crédito. La PD lifetime es la probabilidad de supervivencia
#' compuesta en los años que quedan: 1 - (1 - PD)^años.
stage_ifrs9 <- function(pd_12m, pd_originacion, mora_days, term_months) {
  sicr_triggered <- (pd_12m / max(pd_originacion, 1e-6) >= SICR_RATIO) ||
    (mora_days >= MORA_MILD_DAYS)
  if (mora_days >= MORA_SEVERE_DAYS) {
    return(list(stage = "STAGE_3_DEFAULT", effective_pd = 1.0))
  }
  if (sicr_triggered) {
    years <- max(term_months / 12.0, 1.0)
    return(list(stage = "STAGE_2_LIFETIME_SICR",
                effective_pd = 1.0 - (1.0 - pd_12m) ^ years))
  }
  list(stage = "STAGE_1_PERFORMING_12M", effective_pd = pd_12m)
}


#' Política de underwriting, en el orden en que se aplica de verdad.
#'
#' El rechazo se revisa primero y es absoluto: una mora de 90+ días, un
#' DTI arriba de 60% o un score debajo de 520 significa que el crédito
#' está fuera de apetito, y ninguna otra fortaleza lo rescata.
decide <- function(dti, score, monthly_income, requested_amount,
                   term_months, mora_days) {
  if (mora_days >= MORA_SEVERE_DAYS || dti > REJECT_DTI || score < REJECT_SCORE) {
    return(list(decision = "RECHAZADO",
                motivo = "Riesgo crediticio fuera de apetito (DTI elevado o morosidad severa).",
                monto_maximo = 0.0))
  }
  if (score >= AUTO_SCORE && dti <= AUTO_DTI_MAX) {
    return(list(decision = "APROBADO_AUTOMATICO",
                motivo = "Perfil con excelente solvencia y bajo riesgo de cartera.",
                monto_maximo = requested_amount))
  }
  if (score >= CONDITIONAL_SCORE && dti <= CONDITIONAL_DTI_MAX) {
    return(list(decision = "APROBADO_CONDICIONADO",
                motivo = "Aprobado con ajuste de monto para mantener DTI saludable.",
                monto_maximo = min(requested_amount, monthly_income * 0.35 * term_months)))
  }
  list(decision = "REVISION_MANUAL",
       motivo = "Requiere análisis documental complementario por área de riesgos.",
       monto_maximo = min(requested_amount * 0.75, monthly_income * 0.30 * term_months))
}


#' Evalúa una solicitud: cuota -> DTI -> log-odds -> PD -> score -> stage
#' -> pérdida esperada -> decisión. El mismo orden que el
#' ScoringService de Java y que `evaluate_applicant` de Python, paso
#' por paso. `data` es una lista con nombre; los campos que faltan
#' toman los defaults calibrados (igual que en Python/Java).
#'
#' Devuelve una lista con: score, probabilidad_default_12m_pct,
#' ifrs9_stage, expected_loss_ecl_mxn, decision, motivo,
#' cuota_mensual_estimada, ratio_dti_pct, monto_maximo_sugerido.
evaluate_applicant <- function(data) {
  get_num <- function(name, default) {
    v <- data[[name]]
    if (is.null(v) || length(v) == 0 || is.na(v)) default else as.numeric(v)
  }
  monthly_income <- get_num("ingreso_mensual_neto", 0.0)
  requested_amount <- get_num("monto_solicitado", 0.0)
  term_months <- as.integer(get_num("plazo_meses", 12))
  existing_debts <- get_num("deudas_actuales_mensuales", 0.0)
  mora_days <- as.integer(get_num("max_dias_mora_historica", 0))
  history_months <- as.integer(get_num("antiguedad_crediticia_meses", 0))
  stability_months <- as.integer(get_num("estabilidad_laboral_meses", 0))
  lgd <- get_num("lgd_severidad", LGD_DEFAULT)
  pd_originacion <- get_num("pd_originacion", PD_ORIGINACION_DEFAULT)

  payment <- monthly_payment(requested_amount, term_months)

  # El DTI es el presupuesto de energía del solicitante: ingreso que
  # entra, servicio de deuda que sale. Se calcula CON la cuota nueva
  # incluida, porque la pregunta es si puede cargar el crédito que
  # pide, no las deudas que ya tiene.
  total_monthly_debt <- existing_debts + payment
  dti <- if (monthly_income > 0) total_monthly_debt / monthly_income else 1.0

  logit <- compute_logit(dti, mora_days, history_months, stability_months)

  # La sigmoide: la misma función que en Fermi-Dirac, por la misma
  # razón: salida acotada entre 0 y 1 a partir de una entrada no
  # acotada. exp(-logit) son las odds en contra del default, invertidas.
  pd_12m <- 1.0 / (1.0 + exp(-logit))
  odds <- (1.0 - pd_12m) / max(pd_12m, 1e-9)
  score <- score_from_odds(odds)

  st <- stage_ifrs9(pd_12m, pd_originacion, mora_days, term_months)
  expected_loss <- requested_amount * st$effective_pd * lgd

  dec <- decide(dti, score, monthly_income, requested_amount, term_months, mora_days)

  list(
    score = score,
    probabilidad_default_12m_pct = round2_half_up(pd_12m * 100.0),
    ifrs9_stage = st$stage,
    expected_loss_ecl_mxn = round2_half_up(expected_loss),
    decision = dec$decision,
    motivo = dec$motivo,
    cuota_mensual_estimada = round2_half_up(payment),
    ratio_dti_pct = round2_half_up(dti * 100.0),
    monto_maximo_sugerido = round2_half_up(dec$monto_maximo)
  )
}


#' Puntúa una lista de solicitudes en orden (gemelo del `scoreBatch`
#' del API Java y de `score_batch` de Python).
score_batch <- function(applicants) {
  lapply(applicants, evaluate_applicant)
}
