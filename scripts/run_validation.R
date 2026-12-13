#!/usr/bin/env Rscript
# Valida el motor de scoreo sobre la cartera REAL de LendingClub y
# regenera los artefactos de resultados.
#
# Qué hace, en orden:
#
# 1. Lee el Bronce real (`data/lendingclub_applicants.csv`, 50,000
#    préstamos mapeados desde el parquet verificado de LendingClub).
#    Nada sintético: las semillas 42/43 y el generador de defaults
#    se retiraron con la migración (ver el repo Python).
# 2. Corre el pipeline Bronce -> Plata -> Oro sobre los 50,000.
# 3. Valida sobre los 49,023 préstamos resueltos (Fully Paid vs
#    Charged Off/Default; los 977 Late/En gracia no tienen desenlace
#    y no entran en KS/AUROC/IV): KS, AUROC, Gini, IV por variable.
# 4. Mide la deriva temporal con PSI: desarrollo = originación
#    2007–2014, producción = 2015–2018. La cartera se volvió más
#    riesgosa con el tiempo (default 16.93% vs 21.38%), así que el
#    PSI mide un cambio real de población, no un artefacto.
# 5. Reconcilia la calibración: PD media predicha contra default
#    observado (la razón de ser de la recalibración a -1.2069), y
#    la EL a 12 meses a LGD de contrato (0.45) y a LGD primaria
#    (0.4626) contra la pérdida realizada y contra las EL publicadas
#    por el ADK (por grado) y por portfolio-analytics (por
#    segmento). La EL del motor por stage es la provisión IFRS 9
#    (Stage 3 con PD efectiva 1.0, Stage 2 con PD lifetime): en esta
#    cartera sobre-provisiona, porque el proxy de mora severa marca
#    Stage 3 a préstamos cuyo default real es 21.35%. Eso se
#    documenta en el README en vez de esconderse.
# 6. Regenera la tabla estrella de BI con números reales.
#
# Salidas:
# - outputs/validation_results.json (todas las métricas)
# - outputs/Fact_Scorecard_WoE_PSI_KS.csv (tabla estrella, producción)
#
# Uso: Rscript scripts/run_validation.R   (desde la raíz del repo)
#
# Los números que este script publica son reales: 50,000 préstamos
# de LendingClub, default observado 19.41%. Las únicas cifras citadas
# de otro repo (no recomputadas aquí) son la EL del ADK por grado y
# la de portfolio-analytics por segmento, y se marcan como tales.

# Carga el motor sin depender del directorio de trabajo: el script
# vive en scripts/, el proyecto en su padre. Rscript no deja el
# archivo en sys.frame(); se lee de commandArgs (--file=).
args <- commandArgs(trailingOnly = FALSE)
ofile <- grep("--file=", args, value = TRUE)
script_path <- if (length(ofile) > 0) {
  sub("--file=", "", ofile[1])
} else if (file.exists(file.path("scripts", "run_validation.R"))) {
  "scripts/run_validation.R"
} else {
  "run_validation.R"
}
root <- normalizePath(file.path(dirname(script_path), ".."))
for (f in c("R/engine.R", "R/governance.R", "R/pipeline.R")) {
  source(file.path(root, f))
}

BRONZE_CSV <- file.path(root, "data", "lendingclub_applicants.csv")

# Cartera compartida de los proyectos hermanos (spark-etl, dashboard,
# agent-adk, azure-lake): 24 créditos, EAD $17,955,000, EL $358,595.
SHARED_PORTFOLIO <- file.path(
  dirname(root), "spark-credit-risk-etl", "data", "portfolio_sample.csv"
)

# Corte temporal desarrollo/producción para el PSI. 2014 es el año
# que parte la cartera en dos mitades útiles (17,466 vs 31,557
# resueltos) y separa las vintages viejas de las nuevas.
CORTE_DESARROLLO <- "2014-12"

# LGD primaria de la columna: sum max(funded - total_pymnt, 0) /
# sum funded sobre incumplidos. Se recomputa desde el Bronce; el
# valor publicado es 0.4626.
LGD_PRIMARIA_PUBLICADA <- 0.4626
# EL a 12 meses publicada por el ADK (por grado) y por
# portfolio-analytics (por segmento). Citadas, no recomputadas aquí.
EL_ADK_POR_GRADO_MXN <- 67720539.36
EL_PORTFOLIO_ANALYTICS_POR_SEGMENTO_MXN <- 67645508.69


lgd_y_perdida <- function(bronze) {
  # LGD primaria y secundaria y pérdida realizada, desde el Bronce.
  # Denominador explícito: el `funded_amnt` (aquí
  # `monto_solicitado`) de los préstamos incumplidos, no de toda
  # la cartera y no `out_prncp` — que vale cero en los castigados
  # de este archivo y daría una LGD absurda.
  inc <- bronze[!is.na(bronze$default_observado) & bronze$default_observado == 1, ]
  perdida <- pmax(inc$monto_solicitado - inc$total_pymnt, 0)
  lgd_primaria <- sum(perdida) / sum(inc$monto_solicitado)
  # Secundaria: solo la columna `recoveries` (post-castigo)
  # contra lo financiado. Ignora los ~$70M que los incumplidos
  # sí pagaron en cuotas antes del castigo.
  lgd_secundaria <- 1.0 - sum(inc$recoveries) / sum(inc$monto_solicitado)
  list(
    n_incumplidos = nrow(inc),
    lgd_primaria = round(lgd_primaria, 4),
    lgd_secundaria = round(lgd_secundaria, 4),
    # round2_half_up, no round(): round() de R falla en totales
    # grandes (round(69132969.8, 2) == 69132970). Ver R/engine.R.
    perdida_realizada_mxn = round2_half_up(sum(perdida)),
    ead_incumplidos_mxn = round2_half_up(sum(inc$monto_solicitado))
  )
}


el_12m <- function(silver, lgd) {
  # EL a 12 meses, préstamo por préstamo: PD12m x LGD x EAD.
  # No es la EL del motor por stage (que usa PD lifetime en Stage
  # 2 y PD 1.0 en Stage 3): es la EL a 12 meses comparable con la
  # del ADK y con la pérdida realizada. Usa la PD redondeada a 2
  # decimales, igual que el Python. round2_half_up, no round():
  # round() de R falla en totales grandes. Ver R/engine.R.
  pd12 <- silver$probabilidad_default_12m_pct / 100.0
  round2_half_up(sum(pd12 * lgd * silver$monto_solicitado))
}


reconcile_shared_portfolio <- function() {
  # EL = PD x LGD x EAD sobre la cartera compartida de 24 créditos.
  # Devuelve NULL si el CSV no está presente (el repo es
  # autocontenido sin él); en ese caso la reconciliación se omite,
  # no se inventa.
  if (!file.exists(SHARED_PORTFOLIO)) return(NULL)
  df <- utils::read.csv(SHARED_PORTFOLIO, stringsAsFactors = FALSE)
  df$el <- df$ead * df$pd * df$lgd
  by_segment <- do.call(rbind, lapply(split(df, df$segmento), function(g) {
    data.frame(segmento = g$segmento[1], creditos = nrow(g),
               ead_mxn = round(sum(g$ead), 2), el_mxn = round(sum(g$el), 2),
               stringsAsFactors = FALSE)
  }))
  list(
    fuente = "spark-credit-risk-etl/data/portfolio_sample.csv (cartera compartida)",
    creditos = nrow(df),
    ead_total_mxn = round(sum(df$ead), 2),
    el_total_mxn = round(sum(df$el), 2),
    por_segmento = by_segment
  )
}


main <- function() {
  outputs_dir <- file.path(root, "outputs")
  dir.create(outputs_dir, showWarnings = FALSE, recursive = TRUE)

  bronze <- validate_bronze(load_bronze(BRONZE_CSV))
  silver <- score_to_silver(bronze)
  resolved <- silver[!is.na(silver$default_observado), ]

  # Desarrollo / producción por fecha de originación.
  dev <- resolved[resolved$issue_d <= CORTE_DESARROLLO, ]
  prod <- resolved[resolved$issue_d > CORTE_DESARROLLO, ]

  validation <- gold_validation(resolved)
  psi <- compute_psi(dev$score, prod$score)
  validation$psi <- psi

  band_table <- gold_score_band_table(prod, reference_silver = dev)
  band_path <- file.path(outputs_dir, "Fact_Scorecard_WoE_PSI_KS.csv")
  utils::write.csv(band_table, band_path, row.names = FALSE)

  el_by_stage <- gold_expected_loss_by_stage(resolved)
  lgd <- lgd_y_perdida(bronze)

  # (default == 1) con NA como FALSE: el denominador es 50,000,
  # igual que en Python (la comparación con NA da FALSE).
  default_50k <- !is.na(bronze$default_observado) & bronze$default_observado == 1

  # Reconciliación: NULL si la cartera compartida no está en el
  # checkout (se serializa como JSON null, igual que el Python).
  rec <- reconcile_shared_portfolio()
  if (is.null(rec)) rec <- NA

  results <- list(
    fuente = paste0("LendingClub, Hugging Face zyplai/stabilization-uplift, ",
                    "lending_club/train.parquet (50,000 préstamos, ",
                    "issue_d 2007-07 a 2018-03)"),
    sha256_parquet = paste0("5780cb1819e822325946db81ad2280e6bbab92c1c0412e9",
                            "ac4d5f234d4eb69ab"),
    descarga = "2026-12-04",
    n_total = nrow(bronze),
    n_resueltos = nrow(resolved),
    n_sin_resolver_late_gracia = sum(is.na(bronze$default_observado)),
    nota = paste0("Cartera REAL. Default = Charged Off / Default / ",
                  "policy Charged Off. Sin resolver (Late / En gracia) ",
                  "excluidos de KS/AUROC/IV."),
    tasa_default_observada_50k_pct = round(mean(default_50k) * 100, 2),
    tasa_default_observada_resueltos_pct = round(mean(resolved$default_observado) * 100, 2),
    pd_media_predicha_50k_pct = round(mean(silver$probabilidad_default_12m_pct), 2),
    pd_media_predicha_resueltos_pct = round(mean(resolved$probabilidad_default_12m_pct), 2),
    ks_auroc_gini_resueltos = validation$ks_auroc_gini,
    iv_por_variable_resueltos = validation$iv_por_variable,
    psi_desarrollo_vs_produccion = psi,
    n_desarrollo_2007_2014 = nrow(dev),
    n_produccion_2015_2018 = nrow(prod),
    tasa_default_desarrollo_pct = round(mean(dev$default_observado) * 100, 2),
    tasa_default_produccion_pct = round(mean(prod$default_observado) * 100, 2),
    score_rango_50k = c(min(silver$score), max(silver$score)),
    score_media_50k = round(mean(silver$score), 1),
    el_12m_lgd_contrato_0_45_50k_mxn = el_12m(silver, 0.45),
    el_12m_lgd_primaria_50k_mxn = el_12m(silver, LGD_PRIMARIA_PUBLICADA),
    el_12m_lgd_primaria_resueltos_mxn = el_12m(resolved, LGD_PRIMARIA_PUBLICADA),
    el_adk_por_grado_mxn_citada = EL_ADK_POR_GRADO_MXN,
    el_portfolio_analytics_por_segmento_mxn_citada = EL_PORTFOLIO_ANALYTICS_POR_SEGMENTO_MXN,
    lgd = lgd,
    el_total_motor_por_stage_resueltos_mxn = round2_half_up(sum(resolved$expected_loss_ecl_mxn)),
    ead_total_resueltos_mxn = round2_half_up(sum(resolved$monto_solicitado)),
    el_por_stage_resueltos_mxn = el_by_stage,
    decisiones_50k = as.list(table(silver$decision)),
    stages_50k = as.list(table(silver$ifrs9_stage)),
    tabla_bandas_produccion = band_table,
    reconciliacion_cartera_compartida_24_creditos = rec
  )

  out_path <- file.path(outputs_dir, "validation_results.json")
  jsonlite::write_json(results, out_path, pretty = TRUE, auto_unbox = TRUE,
                       digits = NA, na = "null")
  cat(jsonlite::toJSON(results, pretty = TRUE, auto_unbox = TRUE, digits = NA,
                       na = "null"))
  cat("\n")
  invisible(results)
}

main()
