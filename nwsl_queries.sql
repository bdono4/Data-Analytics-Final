--Query 1. Want to make an analysis table that we will use for later models and analysis.
--It will have one row per regular season match, and include venue, weather, utilisation, etc.
--Using left joins to join venues, teams and weather

SELECT
    m.match_key,
    m.season,
    m.date,
    m.dayofweek,
    m.kickoff_hour,
    m.home_team_id,
    m.away_team_id,
    t.team_name            AS home_team_name,
    m.attendance_filled,
    m.venue_name_clean,
    v.capacity,
    v.year_opened,
    v.metro,
    v.dist_km,
    CAST(m.attendance_filled AS REAL) / v.capacity AS utilisation,
    w.temp_f,
    w.feels_f,
    w.precip_mm,
    w.wind_mph
FROM matches m
LEFT JOIN venues  v ON m.venue_name_clean = v.venue_name_clean
LEFT JOIN weather w ON m.venue_name_clean = w.venue_name_clean
                   AND m.date             = w.date
LEFT JOIN teams   t ON m.home_team_id     = t.home_team_id
ORDER BY m.date
;

-- Q2 labels each home match based on which tercile attendance falls into for that season
-- It also shows which matches are the top of the floor or bottom of peak attendance and how different they are
-- Using terciles because there arent very many home matches per season unfortunatly
-- Using subqueries and window functions. The NTILE3 breaks the rows up by tercile and then adds a column with the window function
-- A second window function compares does the peak vs floor
-- Doing this because I'll use tercile 1 as a dependent variable later. 
-- The degenerate flag is needed because NTILE splits by row position, so a club that sells out every match
-- still gets a "floor" carved out of identical values.

WITH terciles AS (
    SELECT match_key, home_team_id, season, date, attendance_filled,
           NTILE(3) OVER (PARTITION BY home_team_id, season
                          ORDER BY attendance_filled, date) AS gate_tercile
    FROM matches
    WHERE attendance_filled is not null
),
bounds AS (
    SELECT home_team_id, season,
           MAX(CASE WHEN gate_tercile = 1 THEN attendance_filled END) AS floor_top,
           MIN(CASE WHEN gate_tercile = 3 THEN attendance_filled END) AS peak_bottom
    FROM terciles
    GROUP BY home_team_id, season
)
SELECT t.match_key,
       t.gate_tercile,
       CASE WHEN t.gate_tercile = 1 THEN 1 ELSE 0 END AS is_floor_match,
       CASE WHEN b.floor_top >= b.peak_bottom THEN 1 ELSE 0 END AS tercile_degenerate
FROM terciles t
JOIN bounds b ON t.home_team_id = b.home_team_id
             AND t.season       = b.season
;

-- Q3 looks at how many days since the teams's previous home match within the same season
-- Want to look at this as a potential source of friction, maybe people are less inclined to go if games are close together
-- Using window function with lag to return the previous matches date
-- Also using julianday() to turn the two date strings into a day count. This is SQLite's own function

WITH ordered AS (
    SELECT match_key,
           home_team_id,
           season,
           date,
           LAG(date) OVER (PARTITION BY home_team_id, season
                           ORDER BY date) AS prev_home_date
    FROM matches
)
SELECT match_key,
       prev_home_date,
       CAST(julianday(date) - julianday(prev_home_date) AS INTEGER) AS days_since_home
FROM ordered
;

-- Q4 looks at how well the opponent has been preforming prior to this match. Looks at points gained in previous 5 matches
-- Use UNION ALL to turn one row per match into two rows per match so team's away matches count towards points
-- Use SUM() OVER with a frame of ROWS BETWEEN 5 PRECEDING AND 1 PRECEDING adds up the points in that window
-- then the result is joined back onto the away side of each match.
-- Want to see if how well an away team is doing affects attendance

WITH team_match AS (
    SELECT match_key, season, date, home_team_id AS team_id,
           CASE WHEN home_score > away_score THEN 3
                WHEN home_score = away_score THEN 1
                ELSE 0 END AS points
    FROM matches
    UNION ALL
    SELECT match_key, season, date, away_team_id AS team_id,
           CASE WHEN away_score > home_score THEN 3
                WHEN away_score = home_score THEN 1
                ELSE 0 END AS points
    FROM matches
),
form AS (
    SELECT match_key, team_id,
           SUM(points)   OVER w AS form_pts,
           COUNT(points) OVER w AS form_matches
    FROM team_match
    WINDOW w AS (PARTITION BY team_id, season ORDER BY date
                 ROWS BETWEEN 5 PRECEDING AND 1 PRECEDING)
)
SELECT m.match_key,
       f.form_pts     AS away_form_pts,
       f.form_matches AS away_form_matches
FROM matches m
JOIN form f ON f.match_key = m.match_key
           AND f.team_id   = m.away_team_id
;

-- Q5 looks at how well an away side draws attendance at other away matches
-- it shows the mean gate at this club's OTHER away matches in the same season.
-- Running a correlated subquery in the SELECT list
-- Each row it re-queries matches and is filtered to the same away side and season
-- It excludes the current match with match_key <> m.match_key so it's not included in the mean
-- This will be used to check if a popular away team brings more fans to the stadium

SELECT m.match_key,
       (SELECT AVG(o.attendance_filled)
          FROM matches o
         WHERE o.away_team_id = m.away_team_id
           AND o.season       = m.season
           AND o.match_key   <> m.match_key) AS away_draw_mean,
       (SELECT COUNT(o.attendance_filled)
          FROM matches o
         WHERE o.away_team_id = m.away_team_id
           AND o.season       = m.season
           AND o.match_key   <> m.match_key) AS away_draw_n
FROM matches m
;

-- Q6  This looks at the shape of the distribution of terciles. Looking for reasonable distribution of floor to peak
-- This should return one row per club-season with match count, min/mean/max gate, the mean of
-- the bottom and top terciles, and the floor and peak as ratios of the mean.
-- Using NTILE3 again to partition into terciles
-- Then grouping by NTILE(3) in a CTE, then GROUP BY club-season with conditional aggregates
-- Standard Deviation is computed by hand as sqrt(E[x^2] - E[x]^2) because SQLite has no STDDEV.

WITH terciles AS (
    SELECT home_team_id, season, date, attendance_filled,
           NTILE(3) OVER (PARTITION BY home_team_id, season
                          ORDER BY attendance_filled, date) AS gate_tercile
    FROM matches
)
SELECT home_team_id,
       season,
       COUNT(attendance_filled)                AS n_gates,
       MIN(attendance_filled)                  AS min_gate,
       MAX(attendance_filled)                  AS max_gate,
       ROUND(AVG(attendance_filled))           AS mean_gate,
       ROUND(SQRT(AVG(attendance_filled * attendance_filled)
                  - AVG(attendance_filled) * AVG(attendance_filled))) AS sd_gate,
       ROUND(AVG(CASE WHEN gate_tercile = 1 THEN attendance_filled END)) AS floor_mean,
       ROUND(AVG(CASE WHEN gate_tercile = 3 THEN attendance_filled END)) AS peak_mean,
       ROUND(AVG(CASE WHEN gate_tercile = 1 THEN attendance_filled END)
             / AVG(attendance_filled), 3)      AS floor_ratio,
       ROUND(AVG(CASE WHEN gate_tercile = 3 THEN attendance_filled END)
             / AVG(attendance_filled), 3)      AS peak_ratio
FROM terciles
GROUP BY home_team_id, season
ORDER BY season, home_team_id
;

-- Q7 flags matches played in the team's normal venue. Often they will play one off matches at bigger stadiums
-- Using GROUP BY to count matches per club-season-venue
-- Then uses ROW_NUMBER() over a partition of (home_team_id, season) and ordered by that descending
-- Rank 1 is the primary venue and is is joined back onto every match.

WITH venue_counts AS (
    SELECT home_team_id, season, venue_name_clean, COUNT(*) AS n
    FROM matches
    GROUP BY home_team_id, season, venue_name_clean
),
ranked AS (
    SELECT home_team_id, season, venue_name_clean, n,
           ROW_NUMBER() OVER (PARTITION BY home_team_id, season
                              ORDER BY n DESC, venue_name_clean) AS venue_rank
    FROM venue_counts
)
SELECT m.match_key,
       r.venue_name_clean AS primary_venue,
       r.n                AS primary_venue_matches,
       CASE WHEN m.venue_name_clean = r.venue_name_clean THEN 1 ELSE 0 END
            AS is_primary_venue
FROM matches m
JOIN ranked r ON r.home_team_id = m.home_team_id
             AND r.season       = m.season
             AND r.venue_rank   = 1
;

-- Q8  I previously looked at team-season stats across all venues, but it would be good to breakout by primary vs. non primary
-- I will compute each club-season's mean attendance two ways
-- I join matches to the primary_venue table built in Q7, then average when primary venue is 1
-- Then look at how much avg attendance is inflated by playing outside primary venue

SELECT m.home_team_id,
       m.season,
       COUNT(m.attendance_filled)                     AS n_all,
       SUM(p.is_primary_venue)                        AS n_primary,
       ROUND(AVG(m.attendance_filled))                AS mean_all_venues,
       ROUND(AVG(CASE WHEN p.is_primary_venue = 1
                      THEN m.attendance_filled END))  AS mean_primary_only,
       ROUND(100.0 * (AVG(m.attendance_filled)
             / AVG(CASE WHEN p.is_primary_venue = 1
                        THEN m.attendance_filled END) - 1), 1) AS pct_inflated
FROM matches m
JOIN primary_venue p ON m.match_key = p.match_key
GROUP BY m.home_team_id, m.season
ORDER BY pct_inflated DESC
;

-- Q9  Just some baseline season summary stats. Could be useful later

SELECT CAST(season AS TEXT)            AS season,
       COUNT(attendance_filled)        AS matches,
       ROUND(AVG(attendance_filled))   AS mean_gate,
       MIN(attendance_filled)          AS min_gate,
       MAX(attendance_filled)          AS max_gate,
       SUM(attendance_filled)          AS total_attendance
FROM matches
GROUP BY season

UNION ALL

SELECT 'ALL',
       COUNT(attendance_filled),
       ROUND(AVG(attendance_filled)),
       MIN(attendance_filled),
       MAX(attendance_filled),
       SUM(attendance_filled)
FROM matches

ORDER BY season
;

-- Q10  Checking to see if rain lowers attendance. Looking at primary venues only and by band of precipitation
-- joins matches to weather on (venue, date), to the Q8 baseline to take
-- out club size, and to primary_venue to drop one-off hires; a CASE buckets
-- hourly precipitation; GROUP BY the band.

WITH banded AS (
    SELECT m.match_key,
           CAST(m.attendance_filled AS REAL) / b.mean_primary_only
                AS relative_attendance,
           w.precip_mm,
           w.temp_f,
           CASE WHEN w.precip_mm =  0   THEN '1. dry'
                WHEN w.precip_mm <  0.5 THEN '2. trace'
                WHEN w.precip_mm <  2   THEN '3. light'
                ELSE                         '4. moderate plus' END AS rain_band
    FROM matches m
    JOIN weather              w ON m.venue_name_clean = w.venue_name_clean
                               AND m.date             = w.date
    JOIN team_season_baseline b ON m.home_team_id     = b.home_team_id
                               AND m.season           = b.season
    JOIN primary_venue        p ON m.match_key        = p.match_key
    WHERE p.is_primary_venue = 1
)
SELECT rain_band,
       COUNT(*)                             AS matches,
       ROUND(AVG(relative_attendance), 3)   AS mean_relative_attendance,
       ROUND(AVG(precip_mm), 2)             AS mean_precip_mm,
       ROUND(AVG(temp_f), 1)                AS mean_temp_f
FROM banded
GROUP BY rain_band
ORDER BY rain_band
;

