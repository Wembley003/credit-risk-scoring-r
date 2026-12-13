# Corre toda la suite con: Rscript tests/testthat.R   (desde la raíz del repo)
# No es un paquete instalable: el proyecto se corre por archivos
# (R/*.R) y los tests los ejecuta testthat sobre tests/testthat/.

args <- commandArgs(trailingOnly = FALSE)
ofile <- grep("--file=", args, value = TRUE)
script_path <- if (length(ofile) > 0) sub("--file=", "", ofile[1]) else "tests/testthat.R"
project_root <- normalizePath(file.path(dirname(script_path), ".."))

for (f in c("R/engine.R", "R/governance.R", "R/pipeline.R")) {
  source(file.path(project_root, f))
}

results <- testthat::test_dir(
  file.path(project_root, "tests", "testthat"),
  reporter = "summary"
)

# test_dir devuelve un data.frame de resultados; salir con error si
# algo falló, para que el CI (y el humano) lo vea.
failed <- sum(results$failed) + sum(results$error)
if (failed > 0) quit(status = 1)
