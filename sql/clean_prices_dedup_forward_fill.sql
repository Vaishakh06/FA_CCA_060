USE WAREHOUSE fa_wh;
USE DATABASE fa_db;
USE SCHEMA market;

-- Query 1: Row counts per instrument (Part A)
SELECT ticker, COUNT(*) AS row_count, MIN(trade_date) AS start_dt, MAX(trade_date) AS end_dt
FROM fa_db.market.all_prices
GROUP BY ticker
ORDER BY ticker;

-- Query 2: Clean prices (deduplicate + align to NSE trading days + forward-fill)
CREATE OR REPLACE VIEW fa_db.market.clean_prices AS
WITH nse_dates AS (
    SELECT DISTINCT trade_date FROM fa_db.market.all_prices WHERE ticker = 'NSEI'
),
tickers AS (
    SELECT DISTINCT ticker FROM fa_db.market.all_prices
),
grid AS (
    SELECT t.ticker, d.trade_date
    FROM tickers t CROSS JOIN nse_dates d
),
dedup AS (
    SELECT ticker, trade_date, close,
           ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY close DESC) AS rn
    FROM fa_db.market.all_prices
)
SELECT g.ticker,
       g.trade_date,
       d.close AS raw_close,
       COALESCE(d.close, LAST_VALUE(d.close IGNORE NULLS) OVER (
           PARTITION BY g.ticker ORDER BY g.trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       )) AS clean_close
FROM grid g
LEFT JOIN dedup d ON g.ticker = d.ticker AND g.trade_date = d.trade_date AND d.rn = 1;

-- Query 3: Report aligned rows & gaps filled (Part B)
SELECT ticker,
       COUNT(*) AS aligned_rows,
       SUM(CASE WHEN raw_close IS NULL AND clean_close IS NOT NULL THEN 1 ELSE 0 END) AS gaps_filled
FROM fa_db.market.clean_prices
GROUP BY ticker
ORDER BY ticker;

-- Query 4: Compute daily log returns (Part B)
CREATE OR REPLACE VIEW fa_db.market.returns AS
SELECT ticker,
       trade_date,
       clean_close AS close,
       LN(clean_close / LAG(clean_close) OVER (PARTITION BY ticker ORDER BY trade_date)) AS log_ret
FROM fa_db.market.clean_prices;



-- Query 5: Descriptive Statistics (Parts C & G)
SELECT ticker,
       ROUND(AVG(log_ret) * 100, 4)    AS mean_daily_pct,
       ROUND(MEDIAN(log_ret) * 100, 4) AS median_daily_pct,
       ROUND(STDDEV(log_ret) * 100, 4) AS daily_vol_pct,
       ROUND(SKEW(log_ret), 4)         AS skewness,
       ROUND(KURTOSIS(log_ret), 4)     AS excess_kurtosis
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL
GROUP BY ticker
ORDER BY ticker;

-- Query 6: 5x5 Correlation Matrix (Part D)
SELECT a.ticker AS stock_1,
       b.ticker AS stock_2,
       ROUND(CORR(a.log_ret, b.log_ret), 4) AS correlation
FROM fa_db.market.returns a
JOIN fa_db.market.returns b ON a.trade_date = b.trade_date
WHERE a.ticker NOT IN ('NSEI', 'BTC_USD')
  AND b.ticker NOT IN ('NSEI', 'BTC_USD')
  AND a.log_ret IS NOT NULL AND b.log_ret IS NOT NULL
GROUP BY a.ticker, b.ticker
ORDER BY a.ticker, b.ticker;

-- Query 7: Historical-Simulation VaR at 99% confidence, h = 5 days, Rs 10,00,000 (Part E)
SELECT ticker,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 100, 4) AS var99_1d_pct,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 1000000, 2) AS var99_1d_inr,
       ROUND(-PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY log_ret) * 1000000 * SQRT(5), 2) AS var99_5d_inr
FROM fa_db.market.returns
WHERE log_ret IS NOT NULL
  AND ticker NOT IN ('NSEI', 'BTC_USD')
GROUP BY ticker
ORDER BY ticker;

-- Query 8: Annualized Return, Annualized Volatility & Beta vs NIFTY 50 (Part F)
SELECT s.ticker,
       ROUND(AVG(s.log_ret) * 252 * 100, 2) AS ann_return_pct,
       ROUND(STDDEV(s.log_ret) * SQRT(252) * 100, 2) AS ann_vol_pct,
       ROUND(REGR_SLOPE(s.log_ret, m.log_ret), 4) AS beta
FROM fa_db.market.returns s
JOIN fa_db.market.returns m ON s.trade_date = m.trade_date AND m.ticker = 'NSEI'
WHERE s.ticker NOT IN ('NSEI', 'BTC_USD')
  AND s.log_ret IS NOT NULL
GROUP BY s.ticker
ORDER BY beta DESC;

-- Query 9: 3-Sigma Anomaly Detection (Part G)
WITH stats AS (
    SELECT ticker, AVG(log_ret) AS m, STDDEV(log_ret) AS s
    FROM fa_db.market.returns
    WHERE log_ret IS NOT NULL
    GROUP BY ticker
)
SELECT r.ticker,
       r.trade_date,
       ROUND(r.log_ret * 100, 2) AS return_pct,
       ROUND((r.log_ret - x.m) / x.s, 2) AS z_score
FROM fa_db.market.returns r
JOIN stats x ON r.ticker = x.ticker
WHERE ABS(r.log_ret - x.m) > 3 * x.s
  AND r.ticker NOT IN ('NSEI', 'BTC_USD')
ORDER BY r.ticker, r.trade_date;
