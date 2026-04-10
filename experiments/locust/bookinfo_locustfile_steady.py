from locust import HttpUser, task, between

class BookinfoSteadyUser(HttpUser):
    wait_time = between(1, 5)

    @task(5)
    def productpage(self):
        self.client.get("/productpage")

    @task(1)
    def login(self):
        self.client.post("/login", data={"username": "user", "passwd": "password"})
