# Helper de testthat: carga el motor, la gobernanza y el pipeline.
# testthat corre cada archivo en el mismo entorno, así que este helper
# se evalúa una vez antes que los tests.
project_root <- normalizePath(file.path(testthat::test_path(), "..", ".."))
for (f in c("R/engine.R", "R/governance.R", "R/pipeline.R")) {
  source(file.path(project_root, f))
}
BRONZE_CSV <- file.path(project_root, "data", "lendingclub_applicants.csv")
