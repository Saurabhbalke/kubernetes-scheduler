import random
from locust import HttpUser, task, between

class BookinfoSteadyUser(HttpUser):
    """
    Steady traffic profile for Istio Bookinfo.
    Exercises the full service chain:
      productpage → reviews (v1/v2/v3) → ratings
      productpage → details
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

# Purely steady HTTP tasks. No custom LoadTestShape so Locust uses CLI params (-u, -r).
