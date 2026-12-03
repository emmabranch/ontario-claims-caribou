# =============================================================================
# 06_resources.R
# Files for the Staking map and Resources pages, and the range-by-range
# survival analysis on the Analysis page.
#
#   1. Hexagon summary of staking by year (about 10 km hexagons), so the web
#      map can show where claims were staked each year without drawing
#      hundreds of thousands of individual claims.
#   2. Simplified caribou range and province outlines for the web map.
#   3. Range-by-range summary table for download: share under claim, claims
#      staked per year, and median time to cancellation in each range.
#   4. Kaplan-Meier curves by range, for the Analysis page.
#   5. A downloadable chart of the survival curves (PNG).
#
# Uses the same claims as 03_staking_trends.R and 05_analysis.R: active plus
# cancelled claims, excluding the 10 April 2018 MLAS conversions, each located
# by st_point_on_surface().
#
# Outputs:
#   outputs/web/staking_hex.geojson, outputs/web/caribou_ranges.geojson,
#   outputs/web/province.geojson
#   outputs/tables/range_summary.csv, outputs/tables/analysis_survival_by_range.csv
#   outputs/figures/fig3_survival.png
# =============================================================================

library(sf)
library(dplyr)
library(tidyr)
library(readr)
library(purrr)
library(units)
library(survival)
library(ggplot2)
library(here)
source(here("R", "theme_eb.R"))
eb_use("ontario-claims-caribou")

gpkg <- here("data", "processed", "claims_caribou.gpkg")
dir.create(here("outputs", "web"), showWarnings = FALSE)

active    <- st_read(gpkg, layer = "claims_active",    quiet = TRUE)
cancelled <- st_read(gpkg, layer = "claims_cancelled", quiet = TRUE)
ranges    <- st_read(gpkg, layer = "caribou_ranges",   quiet = TRUE) |> st_make_valid()
province  <- st_read(gpkg, layer = "province",         quiet = TRUE) |> st_make_valid()

as_of <- read_csv(here("data", "raw", "download_log.csv"), show_col_types = FALSE) |>
  filter(dataset == "ogsearth_claims") |>
  slice_tail(n = 1) |>
  pull(downloaded_utc) |>
  as.Date()

# ---- 0. Claims, their area, and where they are -------------------------------
claims <- rbind(active, cancelled) |>
  st_make_valid() |>
  filter(!converted_2018)
claims$area_km2 <- as.numeric(set_units(st_area(claims), km^2))
pts <- st_point_on_surface(st_geometry(claims))

range_idx <- st_intersects(pts, ranges)
claims_df <- claims |>
  st_drop_geometry() |>
  mutate(
    range_name = vapply(range_idx, \(i) if (length(i)) ranges$range_name[i[1]] else NA_character_, ""),
    issue_date = as.Date(substr(issue_date, 1, 10)),
    end_date   = as.Date(substr(end_date, 1, 10)),
    cancelled  = record_type == "cancelled"
  )

# ---- 1. Hexagon summary of staking by year ------------------------------------
# Hexagons 10 km across (flat to flat), about 87 km2 each, in the same
# equal-area projection as the claims. Only hexagons with any staking are kept.
hex <- st_make_grid(province, cellsize = 10000, square = FALSE) |>
  st_sf(geometry = _) |>
  mutate(hex_id = row_number())
hex <- hex[lengths(st_intersects(hex, province)) > 0, ]

hex_hit <- st_intersects(pts, hex)
claims_df$hex_id <- hex$hex_id[vapply(hex_hit, \(i) if (length(i)) i[1] else NA_integer_, 1L)]

hex_year <- claims_df |>
  filter(!is.na(hex_id)) |>
  group_by(hex_id, issue_year) |>
  summarise(km2 = sum(area_km2), .groups = "drop") |>
  mutate(issue_year = paste0("y", issue_year)) |>
  pivot_wider(names_from = issue_year, values_from = km2, values_fill = 0) |>
  mutate(across(starts_with("y"), \(x) round(x, 1)))

hex_out <- hex |>
  inner_join(hex_year, by = "hex_id") |>
  mutate(in_range = lengths(st_intersects(st_centroid(geometry), ranges)) > 0) |>
  st_transform(4326)
st_write(hex_out, here("outputs", "web", "staking_hex.geojson"),
         delete_dsn = TRUE, quiet = TRUE, layer_options = "COORDINATE_PRECISION=4")

# ---- 2. Simplified outlines for the web map -----------------------------------
ranges |>
  select(range_name) |>
  st_simplify(dTolerance = 2000, preserveTopology = TRUE) |>
  st_transform(4326) |>
  st_write(here("outputs", "web", "caribou_ranges.geojson"),
           delete_dsn = TRUE, quiet = TRUE, layer_options = "COORDINATE_PRECISION=4")
province |>
  select() |>
  st_simplify(dTolerance = 3000, preserveTopology = TRUE) |>
  st_transform(4326) |>
  st_write(here("outputs", "web", "province.geojson"),
           delete_dsn = TRUE, quiet = TRUE, layer_options = "COORDINATE_PRECISION=4")

# ---- 3. Survival data, overall and by range -----------------------------------
surv_df <- claims_df |>
  filter(!is.na(issue_date), issue_date <= as_of) |>
  mutate(
    stop  = if_else(cancelled & !is.na(end_date), end_date, as_of),
    event = as.integer(cancelled & !is.na(end_date)),
    years = as.numeric(stop - issue_date) / 365.25
  ) |>
  filter(years > 0)

range_surv <- surv_df |> filter(!is.na(range_name))
km_range <- survfit(Surv(years, event) ~ range_name, data = range_surv)
med <- summary(km_range)$table
medians <- tibble(
  range_name = sub("range_name=", "", rownames(med)),
  claims_followed = med[, "records"],
  cancelled = med[, "events"],
  median_years = med[, "median"],
  median_lower = med[, "0.95LCL"],
  median_upper = med[, "0.95UCL"]
)

grid <- seq(0, 8.5, by = 0.05)
km_sum <- summary(km_range, times = grid, extend = TRUE)
km_by_range <- tibble(
  range_name = sub("range_name=", "", as.character(km_sum$strata)),
  years = km_sum$time, still_active = km_sum$surv, n_risk = km_sum$n.risk
)
write_csv(km_by_range, here("outputs", "tables", "analysis_survival_by_range.csv"))

# ---- 4. Range-by-range summary table for download -----------------------------
overlap <- read_csv(here("outputs", "tables", "range_overlap.csv"), show_col_types = FALSE) |>
  filter(range_name != "All ranges") |>
  select(range_name, range_km2, claimed_km2, pct_claimed)

staked <- claims_df |>
  filter(!is.na(range_name)) |>
  count(range_name, issue_year) |>
  mutate(issue_year = paste0("claims_staked_", issue_year)) |>
  pivot_wider(names_from = issue_year, values_from = n, values_fill = 0)

range_summary <- overlap |>
  left_join(medians, by = "range_name") |>
  left_join(staked, by = "range_name") |>
  mutate(across(c(range_km2, claimed_km2), \(x) round(x)),
         across(c(pct_claimed, median_years, median_lower, median_upper), \(x) round(x, 1)),
         claims_as_of = as_of) |>
  arrange(desc(pct_claimed))
write_csv(range_summary, here("outputs", "tables", "range_summary.csv"))

# ---- 5. Downloadable survival chart -------------------------------------------
km_overall <- read_csv(here("outputs", "tables", "analysis_survival_km.csv"), show_col_types = FALSE)
p <- ggplot(km_overall, aes(years, still_active, colour = where, fill = where)) +
  geom_ribbon(aes(ymin = lower, ymax = upper), alpha = 0.2, colour = NA) +
  geom_step(linewidth = 1.1) +
  geom_hline(yintercept = 0.5, linetype = "dashed", colour = eb_col$muted, linewidth = 0.4) +
  scale_colour_manual(NULL, values = c("Inside caribou range" = "#126F00", "Outside caribou range" = eb_col$ink)) +
  scale_fill_manual(NULL, values = c("Inside caribou range" = "#126F00", "Outside caribou range" = eb_col$ink)) +
  scale_x_continuous("Years since staking", breaks = 0:8) +
  scale_y_continuous("Proportion of claims still active", labels = scales::percent, limits = c(0, 1)) +
  labs(title = "Mining claims in Ontario caribou range are kept longer",
       subtitle = paste0("Kaplan-Meier estimates with 95% confidence intervals. Claims staked from April 2018, data as of ",
                         format(as_of, "%d %B %Y"), "."),
       caption = paste("Data: Ontario Ministry of Energy and Mines, OGSEarth (unofficial version); Ontario MECP, Caribou Range Boundary.",
                       "Analysis: Emma Branch, Source to Sea Data (CC BY 4.0).",
                       "Descriptive: not adjusted for location or claim holder. A mining claim is not a mine.", sep = "\n")) +
  theme_eb() +
  theme(legend.position = "top", legend.justification = "left")
ggsave(here("outputs", "figures", "fig3_survival.png"), p, width = 9, height = 6, dpi = 200, bg = eb_col$paper)

# ---- Console summary ---------------------------------------------------------
cat("\nHexagons with staking:", nrow(hex_out), "\n")
cat("Web files:\n"); print(file.size(list.files(here("outputs", "web"), full.names = TRUE)))
cat("\nMedian time to cancellation by range:\n")
print(medians |> arrange(desc(median_years)), n = Inf)
