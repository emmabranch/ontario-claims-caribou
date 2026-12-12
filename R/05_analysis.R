# =============================================================================
# 05_analysis.R
# Statistical analysis for the Analysis page (analysis.qmd).
#
#   1. Trend test: is the share of claims staked inside caribou range changing
#      over time? Quasi-binomial regression on claim counts, 2019 to 2025
#      (full years only), giving an odds ratio per year with a 95% CI.
#   2. Staking rate ratio: claims staked per 1,000 km2 inside the caribou
#      ranges compared with the rest of Ontario, each year and pooled
#      (quasi-Poisson with an area offset).
#   2b. Missisa staking rate ratio: the same comparison for the Missisa range
#      alone (which contains the Ring of Fire) against the rest of Ontario
#      outside the caribou ranges, each year and pooled.
#   3. Sensitivity analysis: (a) overlap with the "Discontinuous Distribution"
#      zone included; (b) the trend test with the partial years 2018 and 2026
#      added back.
#   4. Survival analysis: time from staking to cancellation, inside vs outside
#      caribou range (Kaplan-Meier and Cox proportional hazards). Claims still
#      active on the download date are censored on that date.
#
# Uses the same claims as 03_staking_trends.R: active plus cancelled claims,
# excluding the 10 April 2018 MLAS conversions, each located by
# st_point_on_surface().
#
# Outputs (outputs/tables/): analysis_share_trend.csv, analysis_rate_ratio.csv,
#   analysis_missisa_rate_ratio.csv, analysis_sensitivity_overlap.csv,
#   analysis_survival_km.csv,
#   analysis_survival_cox.csv
# =============================================================================

library(sf)
library(dplyr)
library(tidyr)
library(readr)
library(purrr)
library(units)
library(survival)
library(here)

gpkg <- here("data", "processed", "claims_caribou.gpkg")

active    <- st_read(gpkg, layer = "claims_active",         quiet = TRUE)
cancelled <- st_read(gpkg, layer = "claims_cancelled",      quiet = TRUE)
ranges    <- st_read(gpkg, layer = "caribou_ranges",        quiet = TRUE) |> st_make_valid()
discont   <- st_read(gpkg, layer = "caribou_discontinuous", quiet = TRUE) |> st_make_valid()
province  <- st_read(gpkg, layer = "province",              quiet = TRUE) |> st_make_valid()

as_of <- read_csv(here("data", "raw", "download_log.csv"), show_col_types = FALSE) |>
  filter(dataset == "ogsearth_claims") |>
  slice_tail(n = 1) |>
  pull(downloaded_utc) |>
  as.Date()

km2 <- function(x) as.numeric(set_units(sum(st_area(x)), km^2))

# ---- 0. Claims and where they are --------------------------------------------
claims <- rbind(active, cancelled) |>
  st_make_valid() |>
  filter(!converted_2018)

pts <- st_point_on_surface(st_geometry(claims))
claims_df <- claims |>
  st_drop_geometry() |>
  mutate(
    in_range   = lengths(st_intersects(pts, ranges)) > 0,
    in_discont = lengths(st_intersects(pts, discont)) > 0,
    issue_date = as.Date(substr(issue_date, 1, 10)),
    end_date   = as.Date(substr(end_date, 1, 10)),
    cancelled  = record_type == "cancelled"
  )
table(claims_df$record_type)

range_km2    <- km2(ranges)
province_km2 <- km2(province)
outside_km2  <- province_km2 - range_km2   # the rest of Ontario, including the discontinuous zone

by_year <- claims_df |>
  count(issue_year, in_range) |>
  pivot_wider(names_from = in_range, values_from = n, names_prefix = "in_") |>
  rename(inside = in_TRUE, outside = in_FALSE) |>
  mutate(total = inside + outside, pct_inside = 100 * inside / total) |>
  arrange(issue_year)

full_years <- 2019:2025

# ---- 1. Trend in the share staked inside caribou range ------------------------
trend_fit <- function(d) {
  m  <- glm(cbind(inside, outside) ~ I(issue_year - 2019), data = d, family = quasibinomial())
  s  <- summary(m)$coefficients[2, ]
  tibble(years = paste(min(d$issue_year), "to", max(d$issue_year)),
         odds_ratio_per_year = exp(s[["Estimate"]]),
         lower = exp(s[["Estimate"]] - qt(0.975, m$df.residual) * s[["Std. Error"]]),
         upper = exp(s[["Estimate"]] + qt(0.975, m$df.residual) * s[["Std. Error"]]),
         p_value = s[[4]],
         dispersion = summary(m)$dispersion)
}

share_trend <- bind_rows(
  trend_fit(filter(by_year, issue_year %in% full_years)) |> mutate(analysis = "Main: full years only"),
  trend_fit(by_year) |> mutate(analysis = "Sensitivity: including partial years 2018 and 2026"),
  trend_fit(filter(by_year, issue_year %in% 2019:2024)) |> mutate(analysis = "Sensitivity: excluding 2025")
)
write_csv(share_trend, here("outputs", "tables", "analysis_share_trend.csv"))

# ---- 2. Staking rate ratio, inside vs outside ---------------------------------
rate <- by_year |>
  mutate(
    rate_inside  = 1000 * inside  / range_km2,     # claims per 1,000 km2
    rate_outside = 1000 * outside / outside_km2,
    rate_ratio   = rate_inside / rate_outside,
    lower = exp(log(rate_ratio) - 1.96 * sqrt(1 / inside + 1 / outside)),
    upper = exp(log(rate_ratio) + 1.96 * sqrt(1 / inside + 1 / outside)),
    partial_year = issue_year %in% c(2018, as.integer(format(as_of, "%Y")))
  )

# Pooled over the full years, with year effects and overdispersion
long <- rate |>
  filter(issue_year %in% full_years) |>
  select(issue_year, inside, outside) |>
  pivot_longer(c(inside, outside), names_to = "where", values_to = "claims") |>
  mutate(area = if_else(where == "inside", range_km2, outside_km2),
         where = factor(where, levels = c("outside", "inside")))
m_rr <- glm(claims ~ where + factor(issue_year) + offset(log(area)), data = long, family = quasipoisson())
s_rr <- summary(m_rr)$coefficients["whereinside", ]
pooled <- tibble(
  issue_year = NA_integer_, analysis = "Pooled 2019 to 2025 (quasi-Poisson)",
  rate_ratio = exp(s_rr[["Estimate"]]),
  lower = exp(s_rr[["Estimate"]] - qt(0.975, m_rr$df.residual) * s_rr[["Std. Error"]]),
  upper = exp(s_rr[["Estimate"]] + qt(0.975, m_rr$df.residual) * s_rr[["Std. Error"]])
)
rate_out <- bind_rows(rate |> mutate(analysis = "By year"), pooled) |>
  mutate(range_km2 = range_km2, outside_km2 = outside_km2)
write_csv(rate_out, here("outputs", "tables", "analysis_rate_ratio.csv"))

# ---- 2b. Missisa staking rate ratio, against the rest of Ontario ---------------
# Same method as section 2, for the Missisa range alone. The comparison area is
# Ontario outside all 14 caribou ranges (as in section 2), so the other ranges
# are left out of both sides. Claims are staked in blocks rather than one at a
# time, so the by-year Poisson intervals are too narrow; the pooled
# quasi-Poisson model allows for that overdispersion.
missisa     <- filter(ranges, range_name == "Missisa")
missisa_km2 <- km2(missisa)
claims_df$in_missisa <- lengths(st_intersects(pts, missisa)) > 0

missisa_rate <- claims_df |>
  group_by(issue_year) |>
  summarise(missisa = sum(in_missisa), outside = sum(!in_range), .groups = "drop") |>
  mutate(
    rate_missisa = 1000 * missisa / missisa_km2,    # claims per 1,000 km2
    rate_outside = 1000 * outside / outside_km2,
    rate_ratio   = rate_missisa / rate_outside,
    lower = exp(log(rate_ratio) - 1.96 * sqrt(1 / missisa + 1 / outside)),
    upper = exp(log(rate_ratio) + 1.96 * sqrt(1 / missisa + 1 / outside)),
    partial_year = issue_year %in% c(2018, as.integer(format(as_of, "%Y")))
  ) |>
  arrange(issue_year)

# Pooled over the full years, with year effects and overdispersion
long_m <- missisa_rate |>
  filter(issue_year %in% full_years) |>
  select(issue_year, missisa, outside) |>
  pivot_longer(c(missisa, outside), names_to = "where", values_to = "claims") |>
  mutate(area  = if_else(where == "missisa", missisa_km2, outside_km2),
         where = factor(where, levels = c("outside", "missisa")))
m_rr_m <- glm(claims ~ where + factor(issue_year) + offset(log(area)), data = long_m, family = quasipoisson())
s_rr_m <- summary(m_rr_m)$coefficients["wheremissisa", ]
pooled_m <- tibble(
  issue_year = NA_integer_, analysis = "Pooled 2019 to 2025 (quasi-Poisson)",
  rate_ratio = exp(s_rr_m[["Estimate"]]),
  lower = exp(s_rr_m[["Estimate"]] - qt(0.975, m_rr_m$df.residual) * s_rr_m[["Std. Error"]]),
  upper = exp(s_rr_m[["Estimate"]] + qt(0.975, m_rr_m$df.residual) * s_rr_m[["Std. Error"]]),
  dispersion = summary(m_rr_m)$dispersion
)
missisa_out <- bind_rows(missisa_rate |> mutate(analysis = "By year"), pooled_m) |>
  mutate(missisa_km2 = missisa_km2, outside_km2 = outside_km2, claims_as_of = as_of)
write_csv(missisa_out, here("outputs", "tables", "analysis_missisa_rate_ratio.csv"))

# ---- 3. Sensitivity analysis: discontinuous distribution zone -----------------
active_v <- st_make_valid(active)
footprint_in <- function(zone) {
  hits <- st_intersects(zone, active_v)[[1]]
  if (length(hits) == 0) return(0)
  km2(st_intersection(st_union(st_geometry(active_v)[hits]), st_geometry(zone)))
}
overlap <- read_csv(here("outputs", "tables", "range_overlap.csv"), show_col_types = FALSE) |>
  filter(range_name == "All ranges")
discont_km2         <- km2(discont)
discont_claimed_km2 <- footprint_in(discont)
sens_overlap <- tibble(
  analysis    = c("Main: 14 ranges", "Discontinuous Distribution zone only",
                  "Sensitivity: 14 ranges plus the Discontinuous Distribution zone"),
  area_km2    = c(overlap$range_km2, discont_km2, overlap$range_km2 + discont_km2),
  claimed_km2 = c(overlap$claimed_km2, discont_claimed_km2, overlap$claimed_km2 + discont_claimed_km2)
) |> mutate(pct_claimed = 100 * claimed_km2 / area_km2)
write_csv(sens_overlap, here("outputs", "tables", "analysis_sensitivity_overlap.csv"))

# ---- 4. Survival analysis: time from staking to cancellation ------------------
surv_df <- claims_df |>
  filter(!is.na(issue_date), issue_date <= as_of) |>
  mutate(
    stop  = if_else(cancelled & !is.na(end_date), end_date, as_of),
    event = as.integer(cancelled & !is.na(end_date)),
    years = as.numeric(stop - issue_date) / 365.25,
    where = factor(if_else(in_range, "Inside caribou range", "Outside caribou range"),
                   levels = c("Outside caribou range", "Inside caribou range"))
  ) |>
  filter(years > 0)

km <- survfit(Surv(years, event) ~ where, data = surv_df)
km_grid <- seq(0, 8.5, by = 0.05)
km_sum  <- summary(km, times = km_grid, extend = TRUE)
km_out  <- tibble(
  where = sub("where=", "", as.character(km_sum$strata)),
  years = km_sum$time, still_active = km_sum$surv,
  lower = km_sum$lower, upper = km_sum$upper, n_risk = km_sum$n.risk
)
write_csv(km_out, here("outputs", "tables", "analysis_survival_km.csv"))

# Cox models: crude, and stratified by staking year (so claims are compared with
# others staked in the same year, which share the same renewal rules and
# market conditions). Robust standard errors are not used, so with claims
# staked in blocks the intervals will be somewhat too narrow.
cox_crude <- coxph(Surv(years, event) ~ where, data = surv_df)
cox_strat <- coxph(Surv(years, event) ~ where + strata(issue_year), data = surv_df)
cox_row <- function(m, label) {
  ci <- summary(m)$conf.int
  tibble(model = label, hazard_ratio = ci[1, "exp(coef)"],
         lower = ci[1, "lower .95"], upper = ci[1, "upper .95"])
}
med <- summary(km)$table
cox_out <- bind_rows(
  cox_row(cox_crude, "Crude"),
  cox_row(cox_strat, "Stratified by year staked")
) |>
  mutate(n_claims = nrow(surv_df), n_cancelled = sum(surv_df$event),
         median_inside_years  = med["where=Inside caribou range", "median"],
         median_outside_years = med["where=Outside caribou range", "median"],
         ph_test_p = cox.zph(cox_crude)$table["where", "p"])
write_csv(cox_out, here("outputs", "tables", "analysis_survival_cox.csv"))

# ---- Console summary ---------------------------------------------------------
cat("\n==== Share staked inside caribou range: trend ====\n"); print(share_trend, width = Inf)
cat("\n==== Staking rate ratio, inside vs outside ====\n");   print(rate_out |> select(issue_year, analysis, rate_ratio, lower, upper), n = Inf)
cat("\n==== Missisa staking rate ratio ====\n");              print(missisa_out |> select(issue_year, analysis, missisa, rate_ratio, lower, upper), n = Inf)
cat("\n==== Overlap sensitivity ====\n");                    print(sens_overlap, width = Inf)
cat("\n==== Survival: time to cancellation ====\n");          print(cox_out, width = Inf)
