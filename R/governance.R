# Gobernanza del modelo: WoE/IV, KS/AUROC/Gini y PSI.
#
# Las tres métricas miden cosas distintas y no se sustituyen entre sí:
# WoE/IV dice cuánta señal trae cada variable para separar buenos de
# malos; KS/AUROC dicen cuánto ordena el score (discriminación, no
# calibración: un modelo puede ordenar bien y aun así estimar mal el
# nivel de la PD); PSI dice cuánto se movió la población que llega
# contra la que calibró el modelo. Un PSI alto no dice que el modelo
# esté mal: dice que el mundo cambió y hay que volver a mirar.
#
# Espejo exacto de `compute_woe_iv`, `compute_ks_and_gini` y
# `compute_psi` de `src/credit_scoring_engine.py`. Los detalles de
# implementación que importan para la paridad al cuarto decimal:
#
# - WoE usa quintiles por cuantiles (R `quantile(..., type = 7)` =
#   `numpy.percentile` lineal). Si los quintiles colapsan a menos de
#   2 tramos, el tramo natural es el valor mismo (le pasa al proxy
#   de mora: solo toma 0/45/120 y el 67% de la cartera es 0).
# - KS/AUROC se calculan sobre la PD redondeada a 2 decimales, igual
#   que en Python. OJO: con la PD redondeada hay miles de empates, y
#   el KS máximo cae dentro de un grupo empatado (PD 9.06%, posición
#   23,702 de 49,023), así que el máximo exacto depende del orden de
#   las filas empatadas: `numpy.argsort` (quicksort, no estable) vs
#   `order()` de R (estable). Por eso R reporta KS 0.0971 (sin
#   redondear 0.097105) y Gini 0.1212 (0.121153) mientras el Python
#   reporta KS 0.0970 y Gini 0.1211; el AUROC coincide a 4 decimales
#   (0.5606, sin redondear 0.560577). Es ruido de ordenación en el
#   quinto decimal, no un bug del motor: la PD, el score y la EL de
#   cada préstamo son idénticos en los tres lenguajes.
# - PSI: los cortes son los percentiles de la población esperada, con
#   los extremos en -Inf/Inf, y los porcentajes se acotan a 1e-4.

#' Weight of Evidence (WoE) e Information Value (IV) con suavizado
#' de Laplace.
#'
#' WoE es el logaritmo del cociente entre la proporción de buenos y la
#' proporción de malos en un tramo: ln(%buenos / %malos). Un WoE
#' positivo dice "en este tramo hay más buenos de lo que toca"; uno
#' negativo, lo contrario. Es la misma cantidad que el logaritmo de la
#' razón de verosimilitudes de la teoría de detección de señales:
#' cuánta evidencia aporta el tramo a favor de que el crédito sea bueno.
#'
#' IV suma (dist_buenos - dist_malos) * WoE sobre los tramos: mide
#' cuánta información total trae la variable para separar buenos de
#' malos. Regla práctica: < 0.02 inútil, 0.02-0.10 débil, 0.10-0.30
#' media, > 0.30 fuerte. Un IV > 0.50 suele ser sospechoso: la
#' variable huele a fuga de información.
#'
#' Devuelve una lista con `tabla` (data.frame por tramo: total, malos,
#' buenos, woe, iv_component) e `iv` (total, redondeado a 4).
compute_woe_iv <- function(df, feature_col, target_col, bins = 5) {
  x <- df[[feature_col]]
  y <- df[[target_col]]
  ok <- !is.na(x) & !is.na(y)
  x <- x[ok]
  y <- y[ok]

  # Quintiles por cuantiles; si colapsan a menos de 2 tramos, el
  # tramo natural es el valor mismo.
  edges <- unique(stats::quantile(x, probs = seq(0, 1, length.out = bins + 1),
                                  type = 7, na.rm = TRUE))
  if (length(edges) < 3) {
    bucket <- as.character(x)
  } else {
    bucket <- as.character(cut(x, breaks = edges, include.lowest = TRUE))
  }

  tab <- data.frame(bucket = bucket, y = y)
  agg <- stats::aggregate(y ~ bucket, data = tab,
                          FUN = function(v) c(total = length(v), bads = sum(v)))
  total <- agg$y[, "total"]
  bads <- agg$y[, "bads"]
  goods <- total - bads
  n_buckets <- length(total)
  dist_good <- (goods + 0.5) / (sum(goods) + 0.5 * n_buckets)
  dist_bad <- (bads + 0.5) / (sum(bads) + 0.5 * n_buckets)
  woe <- log(dist_good / dist_bad)
  iv_component <- (dist_good - dist_bad) * woe

  tabla <- data.frame(
    bucket = agg$bucket,
    total = total,
    bads = bads,
    goods = goods,
    woe = woe,
    iv_component = iv_component,
    stringsAsFactors = FALSE
  )
  list(tabla = tabla, iv = round(sum(iv_component), 4))
}


#' Kolmogorov-Smirnov (KS), AUROC y Gini (2*AUC - 1).
#'
#' KS es la distancia máxima entre la distribución acumulada de los
#' malos y la de los buenos, ordenados por PD: en qué punto del
#' ranking el modelo más separa a unos de otros. Gini es el área entre
#' la curva ROC y la diagonal, normalizada: 0 es lanzar una moneda, 1
#' es separación perfecta. Los dos miden discriminación, no
#' calibración.
compute_ks_and_gini <- function(y_true, pd_scores) {
  ord <- order(pd_scores, decreasing = TRUE)
  y_sorted <- y_true[ord]
  n_bad <- sum(y_sorted == 1)
  n_good <- sum(y_sorted == 0)
  cum_bad <- cumsum(y_sorted == 1) / max(n_bad, 1)
  cum_good <- cumsum(y_sorted == 0) / max(n_good, 1)
  ks_stat <- max(abs(cum_bad - cum_good))
  # AUROC trapezoidal sobre las acumuladas: integral de cum_bad
  # respecto a cum_good. (NumPy 2.x lo llama trapezoid; la fórmula
  # es la misma suma de trapecios.)
  auc <- sum(diff(cum_good) * (head(cum_bad, -1) + tail(cum_bad, -1)) / 2)
  gini <- 2.0 * auc - 1.0
  list(
    ks_statistic = round(ks_stat, 4),
    auroc = round(auc, 4),
    gini_coefficient = round(gini, 4)
  )
}


#' Population Stability Index (PSI): cuánto se movió la distribución
#' de scores entre la población de desarrollo y la de producción.
#'
#' PSI = suma sobre bandas de (pct_actual - pct_esperado) *
#' ln(pct_actual / pct_esperado). Es una divergencia: cero si las
#' distribuciones son idénticas, y crece cuando la población que
#' llega ya no se parece a la que calibró el modelo. < 0.10 estable,
#' 0.10-0.25 vigilar, > 0.25 recalibrar.
compute_psi <- function(expected_scores, actual_scores, bins = 10) {
  quantiles <- seq(0, 100, length.out = bins + 1)
  breakpoints <- stats::quantile(expected_scores, probs = quantiles / 100,
                                 type = 7, na.rm = TRUE)
  breakpoints[1] <- -Inf
  breakpoints[length(breakpoints)] <- Inf
  # right = FALSE: intervalos [a, b), como np.histogram de Python.
  # Con scores enteros muchos caen justo en un corte, y el lado al
  # que se asignan mueve el PSI en el tercer decimal (con right =
  # TRUE, el default de R, el PSI sale 0.0513 en vez de 0.0572).
  exp_counts <- hist(expected_scores, breaks = breakpoints, plot = FALSE,
                    right = FALSE)$counts
  act_counts <- hist(actual_scores, breaks = breakpoints, plot = FALSE,
                    right = FALSE)$counts
  exp_pct <- pmax(exp_counts / max(length(expected_scores), 1), 1e-4)
  act_pct <- pmax(act_counts / max(length(actual_scores), 1), 1e-4)
  psi_val <- sum((act_pct - exp_pct) * log(act_pct / exp_pct))
  status <- if (psi_val < 0.10) {
    "STABLE_NO_DRIFT"
  } else if (psi_val < 0.25) {
    "MODERATE_DRIFT_MONITOR"
  } else {
    "SIGNIFICANT_DRIFT_RECALIBRATE"
  }
  list(psi = round(psi_val, 4), drift_status = status)
}
