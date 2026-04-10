import random
from locust import HttpUser, task, between, LoadTestShape
from faker import Faker
fake = Faker()

# Common product IDs from Google Online Boutique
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
    Simulates bursty traffic spikes.
    e.g. 50 users steady, spiking to 200 users every 60 seconds.
    """
    time_limit = 600
    spawn_rate = 20

    def tick(self):
        run_time = self.get_run_time()

        if run_time > self.time_limit:
            return None

        # Every 60 seconds, burst for 15 seconds
        cycle_time = run_time % 60
        if cycle_time < 15:
            user_count = 200
        else:
            user_count = 50

        return (user_count, self.spawn_rate)

class SteadyTrafficShape(LoadTestShape):
    """
    Simulates a steady medium traffic load.
    """
    time_limit = 600
    spawn_rate = 10
    user_count = 100

    def tick(self):
        run_time = self.get_run_time()
        if run_time > self.time_limit:
            return None
        return (self.user_count, self.spawn_rate)
