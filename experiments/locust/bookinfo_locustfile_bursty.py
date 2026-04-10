import os
from locust import HttpUser, task, between, LoadTestShape

class BookinfoBurstyUser(HttpUser):
    wait_time = between(1, 5)

    @task(5)
    def productpage(self):
        self.client.get("/productpage")

    @task(1)
    def login(self):
        self.client.post("/login", data={"username": "user", "passwd": "password"})

class BurstyTrafficShape(LoadTestShape):
    base_users = int(os.environ.get("BASE_USERS", 20))
    burst_users = int(os.environ.get("BURST_USERS", 100))
    burst_duration = 15
    cycle_duration = 60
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

        if spawn_rate <= 0:
            spawn_rate = 1

        return (user_count, spawn_rate)
