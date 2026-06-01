import matplotlib.pyplot as plt
import numpy as np

# Set plot style
plt.style.use('seaborn-v0_8-whitegrid')
plt.rcParams.update({'font.size': 14})

# 1. Latency Percentile Plot (CDF Approximation)
percentiles = [50, 66, 75, 80, 90, 95, 98, 99]
default_latency = [2600, 2800, 2900, 2900, 3400, 3700, 4100, 4200]
ocas_latency = [600, 610, 620, 640, 890, 920, 980, 1000]

plt.figure(figsize=(8, 5))
plt.plot(percentiles, default_latency, marker='o', linestyle='--', color='#d62728', linewidth=2, markersize=8, label='Default Scheduler')
plt.plot(percentiles, ocas_latency, marker='s', linestyle='-', color='#1f77b4', linewidth=2, markersize=8, label='OCAS (Threshold-Triggered)')

plt.title('End-to-End Latency by Percentile\n(Google Online Boutique, 20 Users Steady)', pad=15)
plt.xlabel('Percentile')
plt.ylabel('Latency (ms)')
plt.xticks(percentiles, [f'P{p}' for p in percentiles])
plt.ylim(0, 4500)
plt.legend(loc='upper left')
plt.grid(True, linestyle=':', alpha=0.7)

plt.tight_layout()
plt.savefig('/home/saurabh/Desktop/mtp1/report/Opportunistic Coupling-Aware Scheduler/images/latency_cdf.png', dpi=300)
plt.close()

# 2. Latency Scaling Across Loads Plot (Boutique Steady)
loads = ['20 Users', '100 Users', '300 Users']
# Data extracted from Performance Evaluation tables
default_p50 = [2200, 1917, 2700]
ocas_p50 = [537, 887, 1833]
default_p99 = [3667, 3533, 5400]
ocas_p99 = [1000, 3100, 4267]

x = np.arange(len(loads))
width = 0.2

fig, ax = plt.subplots(figsize=(8, 5))
rects1 = ax.bar(x - 1.5*width, default_p50, width, label='Default P50', color='#ff9896')
rects2 = ax.bar(x - 0.5*width, ocas_p50, width, label='OCAS P50', color='#d62728')
rects3 = ax.bar(x + 0.5*width, default_p99, width, label='Default P99', color='#98df8a')
rects4 = ax.bar(x + 1.5*width, ocas_p99, width, label='OCAS P99', color='#2ca02c')

ax.set_ylabel('Latency (ms)')
ax.set_title('Latency Scaling Under Steady Load\n(Google Online Boutique)', pad=15)
ax.set_xticks(x)
ax.set_xticklabels(loads)
ax.legend(loc='upper left')

plt.tight_layout()
plt.savefig('/home/saurabh/Desktop/mtp1/report/Opportunistic Coupling-Aware Scheduler/images/latency_scaling.png', dpi=300)
plt.close()

print("Plots generated successfully in images directory.")
