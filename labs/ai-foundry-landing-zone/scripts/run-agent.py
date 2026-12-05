#!/usr/bin/env python3
"""Exercise the classic Agents API from the landing-zone jump VM."""
import argparse

from azure.ai.agents import AgentsClient
from azure.identity import DefaultAzureCredential


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project_endpoint")
    parser.add_argument("model", nargs="?", default="gpt-4o")
    args = parser.parse_args()
    with DefaultAzureCredential() as credential, AgentsClient(
        endpoint=args.project_endpoint, credential=credential
    ) as client:
        agent = client.create_agent(model=args.model, name="lz-lab-agent",
                                    instructions="Answer in one sentence.")
        try:
            thread = client.threads.create()
            try:
                client.messages.create(thread_id=thread.id, role="user",
                                       content="Why use private DNS with a private endpoint?")
                run = client.runs.create_and_process(thread_id=thread.id, agent_id=agent.id)
                print(f"Run status: {run.status.value}")
                if run.status != "completed":
                    raise RuntimeError(f"Agent run failed: {run.last_error}")
                for message in client.messages.list(thread_id=thread.id):
                    if message.role == "assistant":
                        for item in message.text_messages:
                            print(item.text.value)
            finally:
                client.threads.delete(thread_id=thread.id)
        finally:
            client.delete_agent(agent.id)


if __name__ == "__main__":
    main()
