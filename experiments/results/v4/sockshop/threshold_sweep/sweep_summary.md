# SockShop Threshold Sweep Results

**Load**: 100 users / steady | **Duration**: 15m
**Formula**: T = mean + k × std | **Generated**: Sunday 12 April 2026 07:33:46 PM IST

## Comparison Table (Averaged OCAS vs Default Baseline)

| k | Threshold | P50 (ms) | P95 (ms) | P99 (ms) | Avg (ms) | RPS | Evictions | Co-loc% |
|---|-----------|----------|----------|----------|----------|-----|-----------|---------|
| **Default** | N/A | 890 | 1100 | 2100 | 908 | 33.6 | N/A | N/A |
| 0.25 | 146ms | 830 | 1430 | 1620 | 783 | 36.4 | 0.7 | 61.4% |
| 0.50 | 170ms | 1100 | 1900 | 2167 | 1013 | 33.1 | 0.7 | 57.9% |
| 1.00 | 219ms | 1100 | 1900 | 2000 | 1008 | 33.2 | 0.0 | 59.7% |
| 1.50 | 268ms | 1100 | 1900 | 2067 | 1026 | 33.0 | 0.0 | 57.9% |

## P99 Improvement over Default

| k | OCAS P99 (avg) | vs Default P99 | Improvement |
|---|----------------|----------------|-------------|
| 0.25 | 1620ms | 2100ms | +22.9% |
| 0.50 | 2167ms | 2100ms | -3.2% |
| 1.00 | 2000ms | 2100ms | +4.8% |
| 1.50 | 2067ms | 2100ms | +1.6% |
