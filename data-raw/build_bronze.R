# Reconstruir el Bronce (`data/lendingclub_applicants.csv`) desde el
# parquet verificado de LendingClub.
#
# Estado: PENDIENTE de implementar. El Bronce ya incluido en `data/`
# es el artefacto real (50,000 préstamos mapeados) y no se toca; este
# archivo documenta cómo se regeneraría, para que nadie lo haga de
# memoria.
#
# Fuente (la misma del gemelo Python):
#   url: https://huggingface.co/datasets/zyplai/stabilization-uplift/resolve/main/lending_club/train.parquet
#   sha256: 5780cb1819e822325946db81ad2280e6bbab92c1c0412e9ac4d5f234d4eb69ab
#   tamaño: 7,116,352 bytes — verificar el SHA-256 ANTES de leerlo.
#
# Pasos:
#   1. Descargar el parquet y verificar el SHA-256.
#   2. Leerlo con el paquete `arrow` (install.packages("arrow")).
#   3. Replicar el mapeo columna por columna de
#      `scripts/build_bronze_lendingclub.py` del repo Python
#      (credit-risk-scoring-engine), con sus proxies documentados:
#      ingreso mensual = annual_inc / 12, DTI desde la cuota a 35%
#      anual, mora histórica desde delinq_2yrs (0/45/120), etc.
#   4. Escribir data/lendingclub_applicants.csv (50,000 filas).
#
# Hasta que el mapeo se replique y se verifique contra el Bronce
# actual fila por fila, este script no hace nada: mejor no construir
# el Bronce que construirlo mal.

stop("build_bronze.R pendiente: replicar scripts/build_bronze_lendingclub.py del repo Python antes de regenerar el Bronce en R.")
