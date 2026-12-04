"""Example: turn stream donations into mid-match effects.

Call on_donation() from your donation platform's webhook or socket handler. It talks to the API
in the game server, so the server must be running. To try it by hand:

    python examples/donation_bot.py 10 SomePlayer
"""

import sys

from dihotbalance import Client, ModError

client = Client()

# The highest tier the amount (in €) reaches runs, on the player the donor named.
TIERS = [
    (2, "refilled their ammo", lambda player: client.action(action="refill", player=player)),
    (5, "halved their cooldowns for 2 minutes",
     lambda player: client.effect(player=player, stat="cooldown", multiply=0.5, duration=120)),
    (10, "doubled the damage they take for 1 minute",
     lambda player: client.effect(player=player, stat="damage_taken", multiply=2, duration=60)),
    (20, "gave them 200 max health for 3 minutes",
     lambda player: client.effect(player=player, stat="max_health", value=200, duration=180)),
]


def on_donation(amount: float, player: str) -> str:
    for minimum, label, run in sorted(TIERS, key=lambda tier: tier[0], reverse=True):
        if amount >= minimum:
            run(player)
            return f"{player}: {label}"
    return "thanks!"


if __name__ == "__main__":
    try:
        print(on_donation(float(sys.argv[1]), sys.argv[2]))
    except ModError as error:
        print(f"not applied: {error}")
