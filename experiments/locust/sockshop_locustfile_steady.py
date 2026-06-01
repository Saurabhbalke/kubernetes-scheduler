"""
Sock Shop — Steady Traffic Locust File

Exercises the full SockShop service chain:
  front-end → catalogue → user → cart → orders → payment → shipping

Fixes:
  - on_start() logs in with test credentials so cart/orders work
  - Uses correct SockShop API paths (JSON API via front-end)
  - Weighted towards catalogue (read-heavy) vs orders (write-heavy)
"""
import json
from locust import HttpUser, task, between

# Default test user credentials shipped with the Sock Shop demo
TEST_USER = "user"
TEST_PASS = "password"
# Static catalogue item ID from the default Sock Shop database
ITEM_ID = "a0a4f044-b040-410d-8ead-4de0446aec7e"


class SockShopSteadyUser(HttpUser):
    wait_time = between(1, 3)

    def on_start(self):
        """Login once per simulated user at the start of the test."""
        with self.client.get(
            f"/login",
            auth=(TEST_USER, TEST_PASS),
            name="/login",
            catch_response=True
        ) as resp:
            if resp.status_code not in (200, 302):
                resp.failure(f"Login failed: {resp.status_code}")

    # ── Homepage (front-end only) ────────────────────────────────
    @task(5)
    def homepage(self):
        self.client.get("/", name="/")

    # ── Catalogue (catalogue-service) ──────────────────────────
    @task(5)
    def browse_catalogue(self):
        self.client.get("/catalogue", name="/catalogue")

    @task(3)
    def get_catalogue_page(self):
        self.client.get("/catalogue?page=1&size=6", name="/catalogue?page=1")

    @task(2)
    def get_item_detail(self):
        self.client.get(f"/catalogue/{ITEM_ID}", name="/catalogue/{id}")

    # ── Cart (cart-service) ─────────────────────────────────────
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

    # ── Orders (orders-service → payment → shipping) ────────────
    @task(1)
    def view_orders(self):
        self.client.get("/orders", name="/orders")
