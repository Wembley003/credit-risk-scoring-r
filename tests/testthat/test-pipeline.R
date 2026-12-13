# Tests del pipeline Bronce -> Plata -> Oro. Espejo de
# test_pipeline.py del gemelo Python.

test_that("el Bronce se carga y se valida", {
  bronze <- load_bronze(BRONZE_CSV)
  expect_equal(nrow(bronze), 50000)
  expect_true(all(REQUIRED_COLUMNS %in% names(bronze)))
  validated <- validate_bronze(bronze)
  expect_equal(nrow(validated), 50000)
  # El ingreso cero se acepta: LendingClub registra annual_inc = 0
  # en 13 préstamos y el motor los tasa con DTI 1.0.
  expect_equal(sum(bronze$ingreso_mensual_neto == 0), 13)
})


test_that("el Bronce inválido se rechaza", {
  bronze <- load_bronze(BRONZE_CSV)
  expect_error(validate_bronze(bronze[, names(bronze) != "monto_solicitado"]),
               "Columnas faltantes")
  bad <- bronze
  bad$monto_solicitado[1] <- -100
  expect_error(validate_bronze(bad), "monto_solicitado debe ser > 0")
  bad <- bronze
  bad$max_dias_mora_historica[1] <- -5
  expect_error(validate_bronze(bad), "no puede ser negativa")
})


test_that("la Plata tiene una fila por solicitud con todas las salidas", {
  bronze <- validate_bronze(load_bronze(BRONZE_CSV))
  silver <- score_to_silver(bronze)
  expect_equal(nrow(silver), nrow(bronze))
  for (col in c("score", "probabilidad_default_12m_pct", "ifrs9_stage",
                "expected_loss_ecl_mxn", "decision", "motivo",
                "cuota_mensual_estimada", "ratio_dti_pct",
                "monto_maximo_sugerido")) {
    expect_true(col %in% names(silver), info = col)
  }
  expect_true(all(silver$score >= 300 & silver$score <= 850))
  expect_true(all(silver$probabilidad_default_12m_pct >= 0 &
                    silver$probabilidad_default_12m_pct <= 100))
  expect_equal(sort(unique(silver$decision)),
               sort(c("APROBADO_CONDICIONADO", "REVISION_MANUAL", "RECHAZADO")))
})


test_that("el Oro agrega sin inventar: EL por stage y tabla por banda", {
  bronze <- validate_bronze(load_bronze(BRONZE_CSV))
  silver <- score_to_silver(bronze)
  el_stage <- gold_expected_loss_by_stage(silver)
  expect_true(all(c("ifrs9_stage", "creditos", "ead_mxn", "el_mxn") %in% names(el_stage)))
  expect_equal(sum(el_stage$creditos), nrow(silver))
  expect_equal(sum(el_stage$ead_mxn), sum(silver$monto_solicitado))
  # La EL total del motor por stage es la provisión IFRS 9, no la
  # EL a 12 meses: Stage 2 provisiona lifetime y Stage 3 con PD 1.0.
  expect_gt(sum(el_stage$el_mxn), sum(silver$expected_loss_ecl_mxn) * 0.9)
  bands <- gold_score_band_table(silver)
  expect_true(all(c("01_Subprime_Critico", "02_Subprime_Revision", "03_Near_Prime") %in%
                    bands$Banda_Score_FICO))
  expect_equal(sum(bands$Solicitudes_Evaluadas), nrow(silver))
})


test_that("EL = PD x LGD x EAD se reconcilia con la cartera compartida de 24 créditos", {
  shared <- file.path(dirname(project_root), "spark-credit-risk-etl",
                      "data", "portfolio_sample.csv")
  skip_if_not(file.exists(shared),
              "la cartera compartida no está en este checkout; la reconciliación se omite, no se inventa")
  df <- utils::read.csv(shared, stringsAsFactors = FALSE)
  df$el <- df$ead * df$pd * df$lgd
  expect_equal(round(sum(df$ead), 2), 17955000.00)
  expect_equal(round(sum(df$el), 2), 358595.00)
})


test_that("run_pipeline devuelve Bronce, Plata y Oro", {
  out <- run_pipeline(BRONZE_CSV)
  expect_equal(nrow(out$bronze), 50000)
  expect_equal(nrow(out$silver), 50000)
  expect_true(all(c("score_band_table", "el_by_stage", "validation") %in% names(out$gold)))
  expect_equal(out$gold$validation$ks_auroc_gini$auroc,
               compute_ks_and_gini(
                 out$silver[!is.na(out$silver$default_observado), ]$default_observado,
                 out$silver[!is.na(out$silver$default_observado), ]$probabilidad_default_12m_pct / 100.0
               )$auroc)
})
