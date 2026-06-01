import random
import os
from locust import HttpUser, task, between, LoadTestShape

class BookinfoBurstyUser(HttpUser):
    """
    Bursty traffic profile for Istio Bookinfo.
    Same task mix as steady, combined with BurstyTrafficShape.
    """
    wait_time = between(1, 5)

    @task(5)
    def productpage(self):
        """Main page — calls reviews + details internally"""
        self.client.get("/productpage", name="/productpage")

    @task(2)
    def productpage_reviews(self):
        """Hit productpage with normal user to trigger review rendering"""
        self.client.get("/productpage?u=normal", name="/productpage?u=normal")

    @task(1)
    def productpage_test_user(self):
        """Hit productpage as test user"""
        self.client.get("/productpage?u=test", name="/productpage?u=test")

    @task(1)
    def health_check(self):
        """Health check endpoint"""
        self.client.get("/health", name="/health")

    @task(1)
    def api_reviews(self):
        """Direct reviews API call"""
        self.client.get("/api/v1/products/0/reviews", name="/api/v1/products/0/reviews")

    @task(1)
    def api_ratings(self):
        """Direct ratings API call"""
        self.client.get("/api/v1/products/0/ratings", name="/api/v1/products/0/ratings")


class BurstyTrafficShape(LoadTestShape):
    """
    Simulates bursty traffic spikes based on ENVs.
    15s burst every 60s cycle.
    """
    base_users = int(os.environ.get("BASE_USERS", 20))
    burst_users = int(os.environ.get("BURST_USERS", 100))
    burst_duration = 15  # seconds of burst
    cycle_duration = 60  # total cycle
    time_limit = 900     # 15 minutes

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

        if spawn_rate <= 0:
            spawn_rate = 1

        return (user_count, spawn_rate)
