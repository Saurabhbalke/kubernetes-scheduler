import matplotlib.pyplot as plt
import numpy as np
import os

# Set plot style
plt.style.use('seaborn-v0_8-whitegrid')
plt.rcParams.update({'font.size': 14})

out_dir = '/home/saurabh/Desktop/mtp1/report/Opportunistic Coupling-Aware Scheduler/images'

# 1. Latency Percentile Plot (CDF Approximation)
percentiles = [50, 66, 75, 80, 90, 95, 98, 99]
default_latency = [2200, 2400, 2700, 2900, 3300, 3500, 3600, 3667]
affinity_latency = [2600, 2800, 3000, 3200, 3600, 3900, 4100, 4167]
ocas_latency = [537, 600, 650, 700, 850, 920, 980, 1000]

plt.figure(figsize=(8, 5))
plt.plot(percentiles, default_latency, marker='o', linestyle='--', color='#d62728', linewidth=2, markersize=8, label='Default Scheduler')
plt.plot(percentiles, affinity_latency, marker='^', linestyle='-.', color='#ff7f0e', linewidth=2, markersize=8, label='Pod Affinity')
plt.plot(percentiles, ocas_latency, marker='s', linestyle='-', color='#1f77b4', linewidth=2, markersize=8, label='OCAS (Threshold-Triggered)')

plt.title('End-to-End Latency by Percentile\n(Google Online Boutique, 20 Users Steady)', pad=15)
plt.xlabel('Percentile')
plt.ylabel('Latency (ms)')
plt.xticks(percentiles, [f'P{p}' for p in percentiles])
plt.ylim(0, 4500)
plt.legend(loc='upper left')
plt.grid(True, linestyle=':', alpha=0.7)

plt.tight_layout()
plt.savefig(os.path.join(out_dir, 'latency_cdf.png'), dpi=300)
plt.close()

# 2. Latency Scaling Across Loads Plot (Boutique Steady) - P50
loads = ['20 Users', '100 Users', '300 Users']
default_p50 = [2200, 1917, 3133]
affinity_p50 = [2600, 2400, 2733]
ocas_p50 = [537, 1383, 2133]

x = np.arange(len(loads))
width = 0.25

fig, ax = plt.subplots(figsize=(8, 5))
rects1 = ax.bar(x - width, default_p50, width, label='Default', color='#ff9896')
rects2 = ax.bar(x, affinity_p50, width, label='Affinity', color='#ffbb78')
rects3 = ax.bar(x + width, ocas_p50, width, label='OCAS', color='#2ca02c')

ax.set_ylabel('Latency (ms)')
ax.set_title('P50 Latency Scaling Under Steady Load\n(Google Online Boutique)', pad=15)
ax.set_xticks(x)
ax.set_xticklabels(loads)
ax.legend(loc='upper left')

plt.tight_layout()
plt.savefig(os.path.join(out_dir, 'latency_scaling_p50.png'), dpi=300)
plt.close()

# 3. Latency Scaling Across Loads Plot (Boutique Steady) - P99
default_p99 = [3667, 3533, 5400]
affinity_p99 = [4167, 3800, 8567]
ocas_p99 = [1000, 3100, 4267]

fig, ax = plt.subplots(figsize=(8, 5))
rects1 = ax.bar(x - width, default_p99, width, label='Default', color='#ff9896')
rects2 = ax.bar(x, affinity_p99, width, label='Affinity', color='#ffbb78')
rects3 = ax.bar(x + width, ocas_p99, width, label='OCAS', color='#2ca02c')

ax.set_ylabel('Latency (ms)')
ax.set_title('P99 Latency Scaling Under Steady Load\n(Google Online Boutique)', pad=15)
ax.set_xticks(x)
ax.set_xticklabels(loads)
ax.legend(loc='upper left')

plt.tight_layout()
plt.savefig(os.path.join(out_dir, 'latency_scaling_p99.png'), dpi=300)
plt.close()

# 4. Throughput Scaling Across Loads Plot (Boutique Steady) - RPS
default_rps = [3.6, 21.0, 48.0]
affinity_rps = [3.4, 19.5, 40.0]
ocas_rps = [5.6, 22.5, 57.2]

fig, ax = plt.subplots(figsize=(8, 5))
rects1 = ax.bar(x - width, default_rps, width, label='Default', color='#aec7e8')
rects2 = ax.bar(x, affinity_rps, width, label='Affinity', color='#ffbb78')
rects3 = ax.bar(x + width, ocas_rps, width, label='OCAS', color='#1f77b4')

ax.set_ylabel('Throughput (Requests/sec)')
ax.set_title('Throughput Scaling Under Steady Load\n(Google Online Boutique)', pad=15)
ax.set_xticks(x)
ax.set_xticklabels(loads)
ax.legend(loc='upper left')

plt.tight_layout()
plt.savefig(os.path.join(out_dir, 'throughput_scaling.png'), dpi=300)
plt.close()

print("Plots generated successfully.")
