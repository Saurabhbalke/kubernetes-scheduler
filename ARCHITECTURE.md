# OCAS + Kinitos: Project Architecture & Code Logic

## 1. In-Depth Working of the Project

This project implements **OCAS (Coupling-Aware Scheduler)** inspired by **Kinitos**, aiming to provide dynamic, network-aware scheduling and descheduling for Kubernetes clusters. 

The primary goal is to minimize network latency between tightly coupled microservices (e.g., a `frontend` heavily talking to a `cartservice`). In standard Kubernetes, the scheduler places pods based on CPU/Memory availability but is blind to real-time network latencies and microservice coupling. This project solves that by automatically discovering network topology and application traffic, then optimally placing and evicting pods.

### The 4-Phase Continuous Workflow
1. **Sensing (Topology & Traffic):** 
   - The cluster continuously measures real-time network latencies securely by pinging between worker nodes.
   - It simultaneously monitors Istio/Prometheus metrics to observe which microservices are exchanging high volumes of traffic.
2. **Analyzing (Coupling & Thresholds):** 
   - Based on real-time traffic statistics ($\lambda$), it calculates a dynamic **traffic threshold** ($\mu_{traffic}$). A pair of services ($A, B$) is officially identified as "Strongly Coupled" if their communication rate satisfies:

     $$
     \lambda_{A,B} > \mu_{traffic}
     $$

   - It also establishes a **latency threshold** ($T_{latency}$) using the Mean ($\mu$) and Standard Deviation ($\sigma$) of the whole cluster's latency matrix:

     $$
     T_{latency} = \mu + \sigma
     $$

   - This knowledge is materialized as Kubernetes custom resources (`NetworkTopology` & `CouplingMap`).
3. **Scheduling (Placing New Pods):** 
   - When Kubernetes wants to start a new pod, the Mutating Webhook intercepts the request. 
   - It checks where the pod's strongly coupled partners are running. By looking at the latency topology, it mathematically ranks all cluster nodes and injects an affinity preference, forcing the native scheduler to pick a node geographically or topologically closest to its partners.
4. **Descheduling (Fixing Bad Placements):** 
   - Since clusters are dynamic, a once-good placement might become bad (e.g., partner pods shifted, or network congestion occurred).
   - An active Descheduler loop constantly evaluates running pods. If a pod's latency to its partners violates the threshold more often than it satisfies it (the **Kinitos Majority Rule**), the pod is deleted (evicted) so it can be re-scheduled optimally by the Webhook.

---

## 2. Logic Behind Each File

### Directory: `crds/`
#### `ocas-crds.yaml`
**Purpose:** Defines the custom database schemas (Custom Resource Definitions) for the project.
**Logic:** It tells Kubernetes how to store state for this specific project. It defines two resources:
1. `NetworkTopology`: Used to store the real-world latency matrix between all nodes.
2. `CouplingMap`: Used to store the dynamically detected list of strongly coupled service pairs and their max allowed latency limit.

---

### Directory: `topology/`
#### `topology_updater.py` (and `topology_generator.py`)
**Purpose:** Discovers node-to-node network conditions.
**Logic:**
- It runs inside the cluster continuously. Every interval (e.g., 2 minutes), it ensures a lightweight `busybox` "probe" pod is running on every single worker node using a DaemonSet.
- It then programmatically issues `ping` commands from those probe pods to the Internal IPs of all other nodes. 
- It processes these pings, builds an NxN matrix of latency numbers, and calculates the overall cluster Mean and Standard Deviation. 
- Finally, it upserts this matrix into the `NetworkTopology` CRD so other components can consume it. (`topology_generator.py` is essentially a standalone script version that groups nodes into "zones" for structural overviews).

---

### Directory: `analyzer/`
#### `analyzer.js`
**Purpose:** Brain of the operation that detects what should be placed together.
**Logic:**
- **Prometheus Query:** It queries `istio_requests_total` to track requests/second ($\lambda$) between all applications in the target namespace.
- **Traffic Thresholding (Algorithm 3):** It dynamically calculates a mean traffic baseline ($\mu_{traffic}$) by analyzing all non-zero traffic connections:

  $$
  \mu_{traffic} = \frac{1}{N_{active}} \sum_{i,j} \lambda_{i,j}
  $$

- **Identify Coupling (Algorithm 1):** Any pair of services ($A, B$) is labeled as "Strongly Coupled" if their traffic exceeds the mean:

  $$
  \lambda_{A,B} > \mu_{traffic}
  $$
- **State Publishing:** It retrieves the latency threshold ($T_{latency}$) from the Topology component, bundles it with the coupled pairs, and saves it into the `CouplingMap` CRD. It also labels nodes identically to preserve legacy compatibility options.

---

### Directory: `webhook/`
#### `webhook_server.js`
**Purpose:** The interrupter that manipulates fresh pod configurations before they are born.
**Logic:**
- **Interception:** Runs an HTTPS server acting as a Kubernetes Mutating Admission Webhook.
- When a pod (e.g., `frontend`) is submitted, it asks the `CouplingMap`: "Who is this pod coupled with?" (e.g., `cartservice`).
- It queries the Kubernetes API to find exactly which nodes are currently hosting the running `cartservice` replicas.
- **Topology-Ranked Affinity:** It pulls the latency matrix from `NetworkTopology`. For every candidate node $n_i$ in the cluster, it computes the total latency "cost" to reach all partner replicas $P$:

  $$
  Cost(n_i) = \sum_{p \in P} latency(n_i, node(p))
  $$

- It transforms this cost into a graded preference weight $W(n_i)$ scaling from 100 for the best node down to 10 for the worst, and injects this array into the pod’s `nodeAffinity` specifications:

  $$
  W(n_i) = \text{round}\left(100 - \frac{Cost(n_i) - Cost_{min}}{Cost_{max} - Cost_{min}} \times 90 \right)
  $$
- **Cold Start:** If it's a cold start (no data available), it prefers centrally connected nodes.

---

### Directory: `descheduler/`
#### `descheduler.js`
**Purpose:** The janitor that cleans up inefficient cluster layouts.
**Logic:**
- Every configured interval, it lists all `Running` pods in the application namespace.
- For each pod, it finds its dependencies in the `CouplingMap` and retrieves real-time latencies from `NetworkTopology`.
- **Kinitos Eviction Rule Evaluation:** For every partner $p$ the pod talks to, it checks the latency to the *closest* partner replica $p_{closest}$.
  - **Violation ($V$):** $latency > T_{latency}$
  - **Satisfaction ($S$):** $latency \le T_{latency}$
- The descheduler applies the strict Kinitos majority rule. The pod is evicted if and only if constraints are more often violated than satisfied AND a feasible alternative node $n_{feasible}$ exists:

  $$
  \text{Evict} = (V > S) \land \exists n_{feasible} : \forall p \in P, \min_{replica \in p} latency(n_{feasible}, node(replica)) \le T_{latency}
  $$
- This gracefully forces Kubernetes to recreate the pod, seamlessly triggering the `webhook` to choose a newly optimized node.
