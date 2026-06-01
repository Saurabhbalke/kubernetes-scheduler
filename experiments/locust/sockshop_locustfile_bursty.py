"""
Sock Shop — Bursty Traffic Locust File
Same task mix as steady, with 15s burst spikes every 60s.
Controlled through BASE_USERS and BURST_USERS env vars set by the runner.
"""
import os
from locust import HttpUser, task, between, LoadTestShape

TEST_USER = "user"
TEST_PASS = "password"
ITEM_ID = "a0a4f044-b040-410d-8ead-4de0446aec7e"


class SockShopBurstyUser(HttpUser):
    wait_time = between(1, 3)

    def on_start(self):
        """Login once per simulated user."""
        with self.client.get(
            "/login",
            auth=(TEST_USER, TEST_PASS),
            name="/login",
            catch_response=True
        ) as resp:
            if resp.status_code not in (200, 302):
                resp.failure(f"Login failed: {resp.status_code}")

    # ── Catalogue ────────────────────────────────────────────────
    @task(5)
    def browse_catalogue(self):
        self.client.get("/catalogue", name="/catalogue")

    @task(3)
    def get_catalogue_page(self):
        self.client.get("/catalogue?page=1&size=6", name="/catalogue?page=1")

    @task(2)
    def get_item_detail(self):
        self.client.get(f"/catalogue/{ITEM_ID}", name="/catalogue/{id}")

    # ── Cart ─────────────────────────────────────────────────────
    @task(3)
    def view_cart(self):
        self.client.get("/cart", name="/cart")

    @task(2)
    def add_to_cart(self):
        self.client.post(
            "/cart",
            json={"id": ITEM_ID, "quantity": 1},
            headers={"Content-Type": "application/json"},
            name="/cart [POST]"
        )

    # ── Homepage ─────────────────────────────────────────────────
    @task(5)
    def homepage(self):
        self.client.get("/", name="/")

    # ── Orders ───────────────────────────────────────────────────
    @task(1)
    def view_orders(self):
        self.client.get("/orders", name="/orders")


class BurstyTrafficShape(LoadTestShape):
    """
    15-second burst spike every 60-second cycle.
    At 4× base load during burst, base load otherwise.
    """
    base_users   = int(os.environ.get("BASE_USERS", 20))
    burst_users  = int(os.environ.get("BURST_USERS", 80))
    burst_duration = 15   # seconds of burst
    cycle_duration = 60   # full cycle length
    time_limit     = 900  # 15 minutes total

    def tick(self):
        run_time = self.get_run_time()
        if run_time > self.time_limit:
            return None

        cycle_time = run_time % self.cycle_duration
        if cycle_time < self.burst_duration:
            return (self.burst_users, max(1, self.burst_users // 2))
        else:
            return (self.base_users, max(1, self.base_users // 5))
