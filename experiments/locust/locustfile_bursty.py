import random
import os
from locust import HttpUser, task, between, LoadTestShape
from faker import Faker
fake = Faker()

PRODUCTS = [
    "0PUK6V6EV0", "1YMWWN1N4O", "2ZYFJ3GM2N", "66VCHSJNUP",
    "6E92ZMYYFZ", "9SIQT8TOJO", "L9ECAV7KIM", "LS4PSXUNUM"
]

class OnlineBoutiqueUser(HttpUser):
    wait_time = between(1, 5)

    @task(3)
    def index(self):
        self.client.get("/")

    @task(2)
    def browse_product(self):
        product_id = random.choice(PRODUCTS)
        self.client.get(f"/product/{product_id}")

    @task(2)
    def view_cart(self):
        self.client.get("/cart")

    @task(1)
    def add_to_cart(self):
        product_id = random.choice(PRODUCTS)
        self.client.post("/cart", data={
            "product_id": product_id,
            "quantity": random.randint(1, 3)
        })

    @task(1)
    def checkout(self):
        self.client.post("/cart/checkout", data={
            "email": "test@example.com",
            "street_address": "123 Main St",
            "zip_code": "12345",
            "city": "Test City",
            "state": "Test State",
            "country": "Test Country",
            "credit_card_number": fake.credit_card_number(card_type="visa"),
            "credit_card_expiration_month": "12",
            "credit_card_expiration_year": "2026",
            "credit_card_cvv": "123"
        })

class BurstyTrafficShape(LoadTestShape):
    """
    Simulates bursty traffic spikes based on ENVs.
    """
    # Environment variables set by the orchestrator
    base_users = int(os.environ.get("BASE_USERS", 20))
    burst_users = int(os.environ.get("BURST_USERS", 100))
    burst_duration = 15 # seconds of burst
    cycle_duration = 60 # total cycle
    time_limit = 900 # 15 minutes

    def tick(self):
        run_time = self.get_run_time()

        if run_time > self.time_limit:
            return None

        cycle_time = run_time % self.cycle_duration
        if cycle_time < self.burst_duration:
            user_count = self.burst_users
            spawn_rate = self.burst_users / 2
        else:
            user_count = self.base_users
            spawn_rate = self.base_users / 5

        # spawn_rate cannot be 0, locust will error
        if spawn_rate <= 0:
            spawn_rate = 1

        return (user_count, spawn_rate)
