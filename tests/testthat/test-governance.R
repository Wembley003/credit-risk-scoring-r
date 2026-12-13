# Tests de gobernanza: KS/AUROC/Gini y PSI sobre datos construidos y
# sobre la cartera real de LendingClub del repo (50,000 préstamos), y
# WoE/IV por variable. Espejo de los tests de gobernanza del gemelo
# Python (test_scoring_engine.py), con los mismos números de
# referencia del README.

test_that("KS, Gini y PSI sobre datos construidos", {
  set.seed(42)
  y_true <- c(rep(0, 400), rep(1, 100))
  pd_scores <- c(runif(400, 0.01, 0.15), runif(100, 0.12, 0.65))
  metrics <- compute_ks_and_gini(y_true, pd_scores)
  expect_gt(metrics$ks_statistic, 0.50)
  expect_gt(metrics$auroc, 0.80)
  base_scores <- rnorm(1000, 640, 45)
  prod_scores_stable <- rnorm(1000, 638, 46)
  psi_res <- compute_psi(base_scores, prod_scores_stable)
  expect_lt(psi_res$psi, 0.10)
  expect_equal(psi_res$drift_status, "STABLE_NO_DRIFT")
})


# La cartera real se puntúa una sola vez y se reusa en los tests
# siguientes: puntuar 50,000 solicitudes toma segundos, no minutos,
# pero no hay razón para hacerlo dos veces.
bronze <- validate_bronze(load_bronze(BRONZE_CSV))
silver <- score_to_silver(bronze)
resolved <- silver[!is.na(silver$default_observado), ]


test_that("WoE/IV sobre la población real de LendingClub", {
  # El DTI es la única variable del motor con señal media
  # (IV 0.1016); el proxy de mora apenas separa (IV 0.0045,
  # igual que el análisis WoE independiente del API Java: las
  # tasas de default por mora son 19.03% / 21.14% / 21.35%,
  # casi planas), y antigüedad y estabilidad son débiles. El
  # motor ordena poco (AUROC 0.56): la señal vive en el score
  # de buró, que este motor no recibe como entrada.
  iv_dti <- compute_woe_iv(resolved, "ratio_dti_pct", "default_observado")$iv
  iv_mora <- compute_woe_iv(resolved, "max_dias_mora_historica", "default_observado")$iv
  iv_hist <- compute_woe_iv(resolved, "antiguedad_crediticia_meses", "default_observado")$iv
  iv_stab <- compute_woe_iv(resolved, "estabilidad_laboral_meses", "default_observado")$iv
  expect_gt(iv_dti, 0.10)
  expect_gt(iv_dti, iv_hist)
  expect_gt(iv_hist, iv_stab)
  expect_lt(iv_mora, 0.02)
  expect_gt(iv_dti, iv_mora)
})


test_that("las métricas de validación sobre la población real coinciden con el reporte", {
  # Los números del README salen de aquí: KS 0.0970, AUROC
  # 0.5606, Gini 0.1211, PSI 0.0572, default observado 19.41%
  # (50k) y PD media predicha 19.15%. Bandas anchas a propósito:
  # el test caza que la validación se rompa, no el cuarto decimal.
  # (El KS puede moverse en el cuarto decimal contra el Python por
  # el orden de los empates en la PD redondeada; ver R/governance.R.)
  metrics <- compute_ks_and_gini(resolved$default_observado,
                                 resolved$probabilidad_default_12m_pct / 100.0)
  expect_gt(metrics$ks_statistic, 0.05)
  expect_lt(metrics$ks_statistic, 0.20)
  expect_gt(metrics$auroc, 0.50)
  expect_lt(metrics$auroc, 0.65)
  expect_lt(abs(metrics$gini_coefficient - (2 * metrics$auroc - 1)), 0.001)

  dev <- resolved[resolved$issue_d <= "2014-12", ]
  prod <- resolved[resolved$issue_d > "2014-12", ]
  psi_res <- compute_psi(dev$score, prod$score)
  expect_lt(psi_res$psi, 0.10)
  expect_equal(psi_res$drift_status, "STABLE_NO_DRIFT")

  default_50k <- !is.na(silver$default_observado) & silver$default_observado == 1
  expect_equal(round(mean(default_50k) * 100, 2), 19.41)
  expect_equal(round(mean(resolved$default_observado) * 100, 2), 19.79)
  expect_equal(round(mean(silver$probabilidad_default_12m_pct), 2), 19.15)
  expect_equal(nrow(silver), 50000)
  expect_equal(nrow(resolved), 49023)
})


test_that("la LGD primaria y la pérdida realizada coinciden con el reporte", {
  inc <- silver[!is.na(silver$default_observado) & silver$default_observado == 1, ]
  perdida <- pmax(inc$monto_solicitado - inc$total_pymnt, 0)
  lgd_primaria <- round(sum(perdida) / sum(inc$monto_solicitado), 4)
  expect_equal(lgd_primaria, 0.4626)
  # round2_half_up, no round(): round() de R falla en totales grandes.
  expect_equal(round2_half_up(sum(perdida)), 69132969.8)
  # EL a 12 meses a LGD primaria (Python: $65,665,493.13).
  pd12 <- silver$probabilidad_default_12m_pct / 100.0
  el_12m <- round2_half_up(sum(pd12 * 0.4626 * silver$monto_solicitado))
  expect_equal(el_12m, 65665493.13)
})


test_that("el JSON de validación existe y trae las métricas del reporte", {
  json_path <- file.path(project_root, "outputs", "validation_results.json")
  skip_if_not(file.exists(json_path),
              "corre scripts/run_validation.R primero para generar outputs/validation_results.json")
  report <- jsonlite::fromJSON(json_path)
  metrics <- report$ks_auroc_gini_resueltos
  expect_gt(metrics$ks_statistic, 0.05)
  expect_lt(metrics$ks_statistic, 0.20)
  expect_gt(metrics$auroc, 0.50)
  expect_lt(metrics$auroc, 0.65)
  expect_lt(abs(metrics$gini_coefficient - (2 * metrics$auroc - 1)), 0.001)
  expect_lt(report$psi_desarrollo_vs_produccion$psi, 0.10)
  expect_equal(report$psi_desarrollo_vs_produccion$drift_status, "STABLE_NO_DRIFT")
  expect_equal(report$tasa_default_observada_50k_pct, 19.41)
  expect_equal(report$tasa_default_observada_resueltos_pct, 19.79)
  expect_equal(report$pd_media_predicha_50k_pct, 19.15)
  expect_equal(report$lgd$lgd_primaria, 0.4626)
  expect_equal(report$lgd$perdida_realizada_mxn, 69132969.8)
  expect_equal(report$n_total, 50000)
  expect_equal(report$n_resueltos, 49023)
})
