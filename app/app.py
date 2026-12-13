import os
from flask import Flask, request, jsonify
import redis

app = Flask(__name__)
r = redis.Redis.from_url(os.environ.get("REDIS_URL", "redis://localhost:6379"))

@app.route("/health")
def health():
    return jsonify(status="ok")

@app.route("/notes", methods=["GET", "POST"])
def notes():
    if request.method == "POST":
        note = request.json.get("text", "")
        r.rpush("notes", note)
        return jsonify(added=note), 201
    items = [n.decode() for n in r.lrange("notes", 0, -1)]
    return jsonify(notes=items)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
