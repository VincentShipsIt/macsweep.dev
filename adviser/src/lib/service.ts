import { db } from "./db";
import { JobService } from "./jobs";

export const jobs = new JobService(db);
