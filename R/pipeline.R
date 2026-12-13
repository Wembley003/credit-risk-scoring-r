# Pipeline Bronce -> Plata -> Oro del motor de scoreo.
#
# La idea es la misma que en los proyectos hermanos (spark-etl,
# azure-lake, y el gemelo Python): cada capa tiene un solo trabajo y la
# siguiente solo lee la anterior. Si la capa Oro da un número raro, se
# baja a la Plata a ver el crédito, y de ahí al Bronce a ver el dato
# crudo. Nada se reescribe en el camino: el Bronce preserva lo que
# llegó, la Plata valida y puntúa, el Oro agrega.
#
# - Bronce: solicitudes tal como llegaron (CSV crudo). Sin limpieza,
#   sin imputación, sin deduplicación: es el registro de lo que se
#   recibió, y si un dato venía mal, ahí queda la evidencia.
# - Plata: solicitudes validadas y puntuadas por el motor
#   (score, PD a 12 meses, stage IFRS 9, EL, decisión, DTI, cuota).
#   Una fila por solicitud, con todas las salidas del motor.
# - Oro: agregados para gobierno del modelo y para BI: métricas de
#   discriminación (KS, AUROC, Gini) y estabilidad (PSI), IV por
#   variable, y la tabla estrella por banda de score.

REQUIRED_COLUMNS <- c(
  "ingreso_mensual_neto",
  "monto_solicitado",
  "plazo_meses",
  "deudas_actuales_mensuales",
  "max_dias_mora_historica",
  "antiguedad_crediticia_meses",
  "estabilidad_laboral_meses"
)

# Columnas opcionales con default calibrado (las mismas del motor).
OPTIONAL_COLUMNS <- c("lgd_severidad", "pd_originacion")


#' Lee el CSV crudo de solicitudes. Bronce: no toca nada.
load_bronze <- function(path) {
  utils::read.csv(path, stringsAsFactors = FALSE)
}


#' Valida el Bronce antes de puntuar.
#'
#' Reglas: columnas requeridas presentes, sin nulos en ellas,
#' ingreso no negativo, monto y plazo positivos, mora no negativa.
#' El ingreso puede ser 0: LendingClub registra annual_inc = 0
#' en 13 préstamos (ingreso no declarado) y el motor los tasa
#' con DTI 1.0, el máximo — un ingreso cero no es un dato roto,
#' es un acreditado sin ingreso declarado. Devuelve una copia;
#' el Bronce original no se modifica.
validate_bronze <- function(df) {
  missing <- setdiff(REQUIRED_COLUMNS, names(df))
  if (length(missing) > 0) {
    stop(paste("Columnas faltantes en Bronce:", paste(missing, collapse = ", ")))
  }
  if (any(is.na(df[, REQUIRED_COLUMNS]))) {
    stop("Bronce con nulos en columnas requeridas")
  }
  if (any(df$ingreso_mensual_neto < 0)) {
    stop("ingreso_mensual_neto no puede ser negativo")
  }
  if (any(df$monto_solicitado <= 0)) {
    stop("monto_solicitado debe ser > 0")
  }
  if (any(df$plazo_meses <= 0)) {
    stop("plazo_meses debe ser > 0")
  }
  if (any(df$max_dias_mora_historica < 0)) {
    stop("max_dias_mora_historica no puede ser negativa")
  }
  df
}


#' Puntúa cada solicitud del Bronce validado. Plata: una fila por
#' solicitud con todas las salidas del motor.
#'
#' Las columnas se extraen como vectores una sola vez: construir la
#' lista de cada solicitud desde `df[i, ]` sería 50,000 subsettings
#' de data.frame, y eso es lo lento de R. Con vectores, puntuar la
#' cartera completa toma segundos.
score_to_silver <- function(df) {
  n <- nrow(df)
  ingreso <- df$ingreso_mensual_neto
  monto <- df$monto_solicitado
  plazo <- df$plazo_meses
  deudas <- df$deudas_actuales_mensuales
  mora <- df$max_dias_mora_historica
  hist <- df$antiguedad_crediticia_meses
  stab <- df$estabilidad_laboral_meses
  lgd <- if ("lgd_severidad" %in% names(df)) df$lgd_severidad else rep(NA_real_, n)
  pd_orig <- if ("pd_originacion" %in% names(df)) df$pd_originacion else rep(NA_real_, n)
  scored <- lapply(seq_len(n), function(i) {
    evaluate_applicant(list(
      ingreso_mensual_neto = ingreso[i],
      monto_solicitado = monto[i],
      plazo_meses = plazo[i],
      deudas_actuales_mensuales = deudas[i],
      max_dias_mora_historica = mora[i],
      antiguedad_crediticia_meses = hist[i],
      estabilidad_laboral_meses = stab[i],
      lgd_severidad = lgd[i],
      pd_originacion = pd_orig[i]
    ))
  })
  silver <- df
  silver$score <- vapply(scored, function(r) r$score, integer(1))
  silver$probabilidad_default_12m_pct <- vapply(
    scored, function(r) r$probabilidad_default_12m_pct, numeric(1))
  silver$ifrs9_stage <- vapply(scored, function(r) r$ifrs9_stage, character(1))
  silver$expected_loss_ecl_mxn <- vapply(
    scored, function(r) r$expected_loss_ecl_mxn, numeric(1))
  silver$decision <- vapply(scored, function(r) r$decision, character(1))
  silver$motivo <- vapply(scored, function(r) r$motivo, character(1))
  silver$cuota_mensual_estimada <- vapply(
    scored, function(r) r$cuota_mensual_estimada, numeric(1))
  silver$ratio_dti_pct <- vapply(scored, function(r) r$ratio_dti_pct, numeric(1))
  silver$monto_maximo_sugerido <- vapply(
    scored, function(r) r$monto_maximo_sugerido, numeric(1))
  silver
}


#' Oro de validación: KS, AUROC, Gini e IV por variable.
#'
#' Necesita la columna de default observado (0/1) en la Plata.
#' Las filas sin desenlace (Late / En gracia, default NA) se
#' excluyen: no son ni buenas ni malas y no pueden entrar en el
#' KS ni en el IV. Si se pasa `reference_scores` (scores de
#' desarrollo), calcula además el PSI contra la Plata actual.
gold_validation <- function(silver, target_col = "default_observado",
                            reference_scores = NULL) {
  if (!target_col %in% names(silver)) {
    stop(paste("Plata sin columna de default observado:", target_col))
  }
  resolved <- silver[!is.na(silver[[target_col]]), ]
  y_true <- resolved[[target_col]]
  pd_scores <- resolved$probabilidad_default_12m_pct / 100.0
  metrics <- compute_ks_and_gini(y_true, pd_scores)
  iv <- list()
  for (feature in c("ratio_dti_pct", "max_dias_mora_historica",
                    "antiguedad_crediticia_meses", "estabilidad_laboral_meses")) {
    iv[[feature]] <- compute_woe_iv(resolved, feature, target_col)$iv
  }
  result <- list(ks_auroc_gini = metrics, iv_por_variable = iv)
  if (!is.null(reference_scores)) {
    result$psi <- compute_psi(reference_scores, resolved$score)
  }
  result
}


#' Oro para BI: tabla estrella por banda de score.
#'
#' Una fila por banda, con solicitudes evaluadas, tasa de
#' aprobación, PD calibrada (promedio de la PD del motor en la
#' banda), PD observada, KS acumulado y DTI promedio.
#'
#' Si se pasa `reference_silver` (población de desarrollo), la
#' columna PSI_Banda trae la contribución de cada banda al PSI
#' total contra esa referencia: (pct_actual - pct_esperado) *
#' ln(pct_actual / pct_esperado). Sin referencia no hay PSI por
#' banda que calcular, y la columna queda en NA en vez de
#' inventar un número.
gold_score_band_table <- function(silver, reference_silver = NULL) {
  band_edges <- c(299, 549, 619, 679, 739, 850)
  band_labels <- c("01_Subprime_Critico", "02_Subprime_Revision", "03_Near_Prime",
                   "04_Prime", "05_Super_Prime")
  band_ranges <- list("01_Subprime_Critico" = c(300, 549),
                      "02_Subprime_Revision" = c(550, 619),
                      "03_Near_Prime" = c(620, 679),
                      "04_Prime" = c(680, 739),
                      "05_Super_Prime" = c(740, 850))
  cut_bands <- function(scores) {
    cut(scores, breaks = band_edges, labels = band_labels, include.lowest = TRUE)
  }
  silver$banda <- cut_bands(silver$score)

  ref_shares <- NULL
  if (!is.null(reference_silver)) {
    ref_bands <- cut_bands(reference_silver$score)
    ref_shares <- prop.table(table(ref_bands))
  }

  rows <- list()
  for (banda in band_labels) {
    group <- silver[silver$banda == banda, ]
    if (nrow(group) == 0) next
    lo_hi <- band_ranges[[banda]]
    approved <- mean(group$decision %in% c("APROBADO_AUTOMATICO", "APROBADO_CONDICIONADO"))
    pd_cal <- mean(group$probabilidad_default_12m_pct) / 100.0
    pd_obs <- if ("default_observado" %in% names(group)) mean(group$default_observado, na.rm = TRUE) else NA
    psi_band <- NA_real_
    if (!is.null(ref_shares)) {
      act_pct <- max(nrow(group) / nrow(silver), 1e-4)
      exp_pct <- max(as.numeric(ref_shares[banda]), 1e-4)
      psi_band <- round((act_pct - exp_pct) * log(act_pct / exp_pct), 4)
    }
    # Decisión típica: la moda del grupo.
    decision_tipica <- names(sort(table(group$decision), decreasing = TRUE))[1]
    rows[[length(rows) + 1]] <- data.frame(
      Banda_Score_FICO = banda,
      Rango_Puntos = paste(lo_hi[1], lo_hi[2], sep = "-"),
      Decision_Motor = decision_tipica,
      Solicitudes_Evaluadas = nrow(group),
      Tasa_Aprobacion_Pct = round(approved * 100, 2),
      PD_Calibrada_Logit = round(pd_cal, 4),
      PD_Observada = if (is.na(pd_obs)) NA else round(pd_obs, 4),
      PSI_Banda = psi_band,
      DTI_Promedio_Pct = round(mean(group$ratio_dti_pct), 2),
      stringsAsFactors = FALSE
    )
  }
  table <- do.call(rbind, rows)

  # KS acumulado por banda: separación entre buenos y malos hasta
  # el final de esa banda, en el orden de peor a mejor score. Se
  # asigna por etiqueta de banda, no por posición: una banda puede
  # venir vacía y no debe desplazar a las demás. Solo entran los
  # préstamos resueltos.
  if ("default_observado" %in% names(silver)) {
    resolved <- silver[!is.na(silver$default_observado), ]
    y <- resolved$default_observado
    ord <- order(resolved$score)
    y_sorted <- y[ord]
    cum_bad <- cumsum(y_sorted == 1) / max(sum(y_sorted == 1), 1)
    cum_good <- cumsum(y_sorted == 0) / max(sum(y_sorted == 0), 1)
    ks_curve <- abs(cum_bad - cum_good)
    sorted_scores <- sort(resolved$score)
    band_ends <- c("01_Subprime_Critico" = 550, "02_Subprime_Revision" = 620,
                   "03_Near_Prime" = 680, "04_Prime" = 740, "05_Super_Prime" = 851)
    ks_by_band <- sapply(names(band_ends), function(banda) {
      c <- sum(sorted_scores < band_ends[[banda]])
      if (c > 0) round(ks_curve[max(c, 1)], 4) else 0.0
    })
    table$KS_Separacion_Acumulada <- ks_by_band[table$Banda_Score_FICO]
  }
  table
}


#' Oro de provisiones: EAD y EL por stage IFRS 9.
#'
#' EAD aquí es el monto solicitado (la exposición al originar);
#' EL es la del motor (PD efectiva x LGD x EAD). La suma de EL por
#' stage es la provisión total de la cartera puntuada.
gold_expected_loss_by_stage <- function(silver) {
  stages <- sort(unique(silver$ifrs9_stage))
  rows <- lapply(stages, function(st) {
    group <- silver[silver$ifrs9_stage == st, ]
    ead <- sum(group$monto_solicitado)
    el <- sum(group$expected_loss_ecl_mxn)
    data.frame(
      ifrs9_stage = st,
      creditos = nrow(group),
      ead_mxn = ead,
      el_mxn = el,
      el_sobre_ead_pct = round(el / ead * 100, 2),
      stringsAsFactors = FALSE
    )
  })
  do.call(rbind, rows)
}


#' Bronce -> Plata -> Oro en una llamada. Devuelve las tres capas
#' y los agregados de validación (si la Plata trae default
#' observado).
run_pipeline <- function(bronze_path) {
  bronze <- load_bronze(bronze_path)
  bronze <- validate_bronze(bronze)
  silver <- score_to_silver(bronze)
  gold <- list(
    score_band_table = gold_score_band_table(silver),
    el_by_stage = gold_expected_loss_by_stage(silver)
  )
  if ("default_observado" %in% names(silver)) {
    gold$validation <- gold_validation(silver)
  }
  list(bronze = bronze, silver = silver, gold = gold)
}
