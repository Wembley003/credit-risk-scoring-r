# Tests del motor de scoreo.
#
# Dos familias, iguales que en el gemelo Python:
#
# 1. Paridad Python/Java: los seis casos de referencia del API
#    `credit-risk-scoring-api-java` (commit 305c0a68, recalibrado el
#    4 dic 2026 sobre LendingClub real), con los números exactos que
#    ese servicio verificó en vivo (623/315/655/433/531/545, rango
#    300-655, batch [623, 315]). Si el R y el Python/Java discrepan
#    en un decimal, estos tests lo cazan. Los puntajes viejos de la
#    calibración sintética (658/349/689/467/565/580) quedaron
#    retirados: cada score bajó 34.25 puntos al mover el intercepto
#    de -1.8 a -1.2069.
#
# 2. Reglas del motor: redondeo mitad hacia arriba (el de Java),
#    defaults calibrados, y que ningún perfil alcanza la aprobación
#    automática con esta calibración.

# -- casos de referencia Java (inputs exactos de ScoringServiceTest) -----

CASE_A <- list(
  ingreso_mensual_neto = 58000, monto_solicitado = 180000, plazo_meses = 24,
  deudas_actuales_mensuales = 6500, max_dias_mora_historica = 0,
  antiguedad_crediticia_meses = 48, estabilidad_laboral_meses = 30
)
CASE_B <- list(
  ingreso_mensual_neto = 30000, monto_solicitado = 100000, plazo_meses = 12,
  deudas_actuales_mensuales = 5000, max_dias_mora_historica = 120,
  antiguedad_crediticia_meses = 6, estabilidad_laboral_meses = 3
)
CASE_C <- list(
  ingreso_mensual_neto = 90000, monto_solicitado = 120000, plazo_meses = 12,
  deudas_actuales_mensuales = 2000, max_dias_mora_historica = 0,
  antiguedad_crediticia_meses = 60, estabilidad_laboral_meses = 48
)
CASE_D <- list(
  ingreso_mensual_neto = 40000, monto_solicitado = 200000, plazo_meses = 36,
  deudas_actuales_mensuales = 8000, max_dias_mora_historica = 45,
  antiguedad_crediticia_meses = 24, estabilidad_laboral_meses = 12,
  lgd_severidad = 0.5, pd_originacion = 0.02
)
CASE_E <- list(
  ingreso_mensual_neto = 50000, monto_solicitado = 150000, plazo_meses = 18,
  deudas_actuales_mensuales = 10000, max_dias_mora_historica = 0,
  antiguedad_crediticia_meses = 18, estabilidad_laboral_meses = 10
)
CASE_F <- list(
  ingreso_mensual_neto = 20000, monto_solicitado = 150000, plazo_meses = 24,
  deudas_actuales_mensuales = 8000, max_dias_mora_historica = 0,
  antiguedad_crediticia_meses = 48, estabilidad_laboral_meses = 36
)


test_that("paridad: caso A, solicitud de referencia", {
  # La PD (6.26%) es 2.09x la PD de originación (3%), así que el
  # caso A cae en Stage 2 aunque no tenga mora: eso es SICR.
  res <- evaluate_applicant(CASE_A)
  expect_equal(res$score, 623)
  expect_equal(res$probabilidad_default_12m_pct, 6.26)
  expect_equal(res$ifrs9_stage, "STAGE_2_LIFETIME_SICR")
  expect_equal(res$expected_loss_ecl_mxn, 9818.83)
  expect_equal(res$decision, "APROBADO_CONDICIONADO")
  expect_equal(res$cuota_mensual_estimada, 10533.35)
  expect_equal(res$ratio_dti_pct, 29.37)
  expect_equal(res$monto_maximo_sugerido, 180000.0)
})


test_that("paridad: caso B, mora severa es Stage 3", {
  res <- evaluate_applicant(CASE_B)
  expect_equal(res$score, 315)
  expect_equal(res$probabilidad_default_12m_pct, 93.36)
  expect_equal(res$ifrs9_stage, "STAGE_3_DEFAULT")
  expect_equal(res$expected_loss_ecl_mxn, 45000.0)
  expect_equal(res$decision, "RECHAZADO")
  expect_equal(res$cuota_mensual_estimada, 9996.30)
  expect_equal(res$ratio_dti_pct, 49.99)
  expect_equal(res$monto_maximo_sugerido, 0.0)
})


test_that("paridad: caso C, perfil fuerte con aprobación condicionada", {
  # Perfil fuerte, 655, pero el tier automático empieza en 680 y
  # el mejor score alcanzable es 655: ni el mejor perfil se
  # auto-aprueba con esta calibración. Bajar el umbral para
  # recuperar el tier sería aprobar créditos más riesgosos con
  # el mismo sello.
  res <- evaluate_applicant(CASE_C)
  expect_equal(res$score, 655)
  expect_equal(res$probabilidad_default_12m_pct, 3.71)
  expect_equal(res$ifrs9_stage, "STAGE_1_PERFORMING_12M")
  expect_equal(res$expected_loss_ecl_mxn, 2002.31)
  expect_equal(res$decision, "APROBADO_CONDICIONADO")
  expect_equal(res$cuota_mensual_estimada, 11995.56)
  expect_equal(res$ratio_dti_pct, 15.55)
  expect_equal(res$monto_maximo_sugerido, 120000.0)
})


test_that("paridad: caso D, SICR mueve a Stage 2 con PD lifetime", {
  res <- evaluate_applicant(CASE_D)
  expect_equal(res$score, 433)
  expect_equal(res$probabilidad_default_12m_pct, 64.41)
  expect_equal(res$ifrs9_stage, "STAGE_2_LIFETIME_SICR")
  expect_equal(res$expected_loss_ecl_mxn, 95491.09)
  expect_equal(res$decision, "RECHAZADO")
  expect_equal(res$cuota_mensual_estimada, 9047.21)
  expect_equal(res$ratio_dti_pct, 42.62)
})


test_that("paridad: caso E, perfil medio en revisión manual", {
  res <- evaluate_applicant(CASE_E)
  expect_equal(res$score, 531)
  expect_equal(res$probabilidad_default_12m_pct, 24.84)
  expect_equal(res$ifrs9_stage, "STAGE_2_LIFETIME_SICR")
  expect_equal(res$expected_loss_ecl_mxn, 23521.42)
  expect_equal(res$decision, "REVISION_MANUAL")
  expect_equal(res$cuota_mensual_estimada, 10829.61)
  expect_equal(res$ratio_dti_pct, 41.66)
  expect_equal(res$monto_maximo_sugerido, 112500.0)
})


test_that("paridad: caso F, el veto por DTI rechaza sin importar el score", {
  res <- evaluate_applicant(CASE_F)
  expect_equal(res$score, 545)
  expect_equal(res$probabilidad_default_12m_pct, 20.47)
  expect_equal(res$ifrs9_stage, "STAGE_2_LIFETIME_SICR")
  expect_equal(res$expected_loss_ecl_mxn, 24810.90)
  expect_equal(res$ratio_dti_pct, 83.89)
  expect_equal(res$decision, "RECHAZADO")
  expect_equal(res$monto_maximo_sugerido, 0.0)
})


test_that("paridad: el batch puntúa en orden", {
  results <- score_batch(list(CASE_A, CASE_B))
  expect_length(results, 2)
  expect_equal(vapply(results, function(r) r$score, integer(1)), c(623, 315))
})


test_that("paridad: el rango de score es 300-655", {
  # Los pesos acotan el logit entre -3.2569 (mejor evidencia) y
  # +3.2931 (peor): en la regla 600-a-10:1, PDO 40, eso es 655 y
  # 300 — el peor perfil choca con el riel de 300. Los rieles
  # 300 y 850 son guardarraíles para futuras recalibraciones,
  # no scores que esta calibración alcance por arriba.
  best <- evaluate_applicant(list(
    ingreso_mensual_neto = 500000, monto_solicitado = 10000,
    plazo_meses = 12, deudas_actuales_mensuales = 0,
    max_dias_mora_historica = 0, antiguedad_crediticia_meses = 120,
    estabilidad_laboral_meses = 120))
  worst <- evaluate_applicant(list(
    ingreso_mensual_neto = 5000, monto_solicitado = 500000,
    plazo_meses = 12, deudas_actuales_mensuales = 20000,
    max_dias_mora_historica = 365, antiguedad_crediticia_meses = 0,
    estabilidad_laboral_meses = 0))
  expect_equal(best$score, 655)
  expect_equal(best$probabilidad_default_12m_pct, 3.71)
  expect_equal(best$expected_loss_ecl_mxn, 166.86)
  expect_equal(worst$score, 300)
  expect_equal(worst$probabilidad_default_12m_pct, 96.42)
  expect_equal(worst$expected_loss_ecl_mxn, 225000.0)
  expect_true(best$score >= 300 && best$score <= 850)
  expect_true(worst$score >= 300 && worst$score <= 850)
})


test_that("LGD y PD de originación omitidas usan los defaults calibrados", {
  with_defaults <- evaluate_applicant(CASE_A)
  explicit <- evaluate_applicant(c(CASE_A,
                                   list(lgd_severidad = 0.45, pd_originacion = 0.03)))
  expect_equal(with_defaults$score, explicit$score)
  expect_equal(with_defaults$expected_loss_ecl_mxn, explicit$expected_loss_ecl_mxn)
})


test_that("el redondeo es mitad hacia arriba, como Math.round de Java", {
  # R round() es mitad al par; el motor usa mitad hacia arriba.
  expect_equal(round2_half_up(0.125), 0.13)
  expect_equal(round_int_half_up(2.5), 3L)
  expect_equal(round_int_half_up(348.5), 349L)
})


test_that("ningún perfil alcanza la aprobación automática", {
  # El mejor perfil posible puntúa 655 y el tier automático
  # empieza en 680: con esta calibración la aprobación
  # automática no existe. El perfil prime queda condicionado.
  prime <- list(
    ingreso_mensual_neto = 65000,
    monto_solicitado = 120000,
    plazo_meses = 24,
    deudas_actuales_mensuales = 4000,
    max_dias_mora_historica = 0,
    antiguedad_crediticia_meses = 60,
    estabilidad_laboral_meses = 36
  )
  res <- evaluate_applicant(prime)
  expect_equal(res$score, 655)
  expect_true(res$score >= 300 && res$score < 680)
  expect_equal(res$decision, "APROBADO_CONDICIONADO")
  expect_equal(res$ifrs9_stage, "STAGE_1_PERFORMING_12M")
})


test_that("Stage 3 y rechazo con 90+ días de mora", {
  subprime <- list(
    ingreso_mensual_neto = 20000,
    monto_solicitado = 150000,
    plazo_meses = 12,
    deudas_actuales_mensuales = 8000,
    max_dias_mora_historica = 120,
    antiguedad_crediticia_meses = 6,
    estabilidad_laboral_meses = 3
  )
  res <- evaluate_applicant(subprime)
  expect_equal(res$decision, "RECHAZADO")
  expect_equal(res$ifrs9_stage, "STAGE_3_DEFAULT")
  expect_equal(res$monto_maximo_sugerido, 0.0)
})
