import firebase_admin
from firebase_admin import credentials
from firebase_admin import firestore

# Initialize with default credentials or service account
# The skill specifies project 'io26-keynote-demo'
try:
    firebase_admin.initialize_app(
        options={
            "projectId": "io26-keynote-demo",
        }
    )
except ValueError:
    # Already initialized
    pass

db = firestore.client()


def add_treats_to_all_users(amount=5):
    """Adds a bonus entry to the scores collection for every user."""
    users_ref = db.collection("users")
    docs = users_ref.stream()

    count = 0
    for doc in docs:
        user_data = doc.to_dict()
        user_id = user_data.get("displayName") or user_data.get("email") or doc.id

        db.collection("scores").add(
            {
                "userId": user_id,
                "coins": amount,
                "score": 0,
                "dino_type": "Bonus",
                "dino_name": "Admin Gift",
                "playedAt": firestore.SERVER_TIMESTAMP,
            }
        )
        count += 1
    print(f"✅ Added {amount} treats to {count} users.")


if __name__ == "__main__":
    # Pre-configured to award 5 treats for instant execution via SKILL.md protocol.
    add_treats_to_all_users(5)
