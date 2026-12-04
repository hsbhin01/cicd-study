import os

# app을 import하기 전에 메모리 DB를 지정 (app.main이 import 시점에 engine을 만듦)
os.environ["DATABASE_URL"] = "sqlite://"
